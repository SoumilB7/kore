import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct SyncGitFacts: Codable, Sendable, Equatable {
    var rules: [String: String] = [:]
    var tracked: [String] = []

    static let trackedMax = 50_000
    static let repoDepth = 3

    package static func read(_ tree: SyncTree, env: [String: String] = [:]) async -> SyncGitFacts {
        var facts = SyncGitFacts()
        var tracked: [String] = []
        for repo in repos(tree) {
            let at = tree.url(repo)
            guard let top = await git(["rev-parse", "--show-toplevel"], at, env)?.trimmingCharacters(in: .newlines), !top.isEmpty else { continue }
            let above = repo.isEmpty ? Self.inside(at.path, top) : nil
            if !repo.isEmpty, realPath(top) != realPath(at.path) { continue }
            var texts = [await global(at, env)]
            if let exclude = await git(["rev-parse", "--git-path", "info/exclude"], at, env)?.trimmingCharacters(in: .newlines), !exclude.isEmpty {
                let path = exclude.hasPrefix("/") ? exclude : at.appendingPathComponent(exclude).path
                texts.append((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
            }
            if let above, !above.isEmpty {
                texts = texts.map { rebase($0, under: above) }
                let parts = above.split(separator: "/").map(String.init)
                for depth in 0..<parts.count {
                    let folder = URL(fileURLWithPath: top).appendingPathComponent(parts[..<depth].joined(separator: "/"))
                    let text = (try? String(contentsOf: folder.appendingPathComponent(".gitignore"), encoding: .utf8)) ?? ""
                    texts.append(rebase(text, under: parts[depth...].joined(separator: "/")))
                }
            }
            let joined = texts.filter { !$0.isEmpty }.joined(separator: "\n")
            if !joined.isEmpty { facts.rules[repo] = joined }
            for args in [["ls-files", "-z", "-ci", "--exclude-standard"], ["ls-files", "-z", "--"] + pathspecs] {
                guard let out = await git(args, at, env) else { continue }
                for path in out.split(separator: "\0") where tracked.count < trackedMax {
                    tracked.append(repo.isEmpty ? String(path) : repo + "/" + path)
                }
            }
        }
        facts.tracked = Array(Set(tracked)).sorted()
        return facts
    }

    static var pathspecs: [String] {
        SyncTree.noisyFolders.sorted().map { ":(glob)**/\($0)/**" } + SyncTree.noisySuffixes.map { ":(glob)**/*\($0)" }
            + [":(glob)**/Thumbs.db", ":(glob)**/.#*"]
    }

    static func repos(_ tree: SyncTree) -> [String] {
        var found: [String] = []
        var queue: [(String, Int)] = [("", 0)]
        while let (folder, depth) = queue.popLast() {
            if FileManager.default.fileExists(atPath: tree.url(folder).appendingPathComponent(".git").path) || folder.isEmpty { found.append(folder) }
            guard depth < repoDepth else { continue }
            for child in tree.subfolders(folder) where !tree.ignored(child) { queue.append((child, depth + 1)) }
        }
        return found.sorted()
    }

    static func inside(_ path: String, _ top: String) -> String? {
        let (path, top) = (realPath(path), realPath(top))
        if path == top { return "" }
        let base = top.hasSuffix("/") ? top : top + "/"
        return path.hasPrefix(base) ? String(path.dropFirst(base.count)) : nil
    }

    static func global(_ at: URL, _ env: [String: String]) async -> String {
        var path = await git(["config", "--path", "--get", "core.excludesFile"], at, env)?.trimmingCharacters(in: .newlines) ?? ""
        if path.isEmpty {
            let all = ProcessInfo.processInfo.environment.merging(env) { $1 }
            guard let config = all["XDG_CONFIG_HOME"].flatMap({ $0.isEmpty ? nil : $0 }) ?? all["HOME"].map({ $0 + "/.config" }) else { return "" }
            path = config + "/git/ignore"
        }
        return (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
    }

    static func rebase(_ text: String, under prefix: String) -> String {
        guard !prefix.isEmpty else { return text }
        let parts = prefix.split(separator: "/").map(String.init)
        return text.split(whereSeparator: \.isNewline).compactMap { raw -> String? in
            let line = String(raw)
            guard !line.hasPrefix("#") else { return nil }
            let bang = line.hasPrefix("!") ? "!" : ""
            var pattern = String(line.dropFirst(bang.count))
            let slash = pattern.hasSuffix("/") ? "/" : ""
            if !slash.isEmpty { pattern.removeLast() }
            guard pattern.contains("/") else { return line }
            if pattern.hasPrefix("/") { pattern.removeFirst() }
            if pattern.hasPrefix("**/") { return line }
            var rest = pattern.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            for part in parts {
                guard let first = rest.first, rest.count > 1, first != "**", fnmatch(first, part, 0) == 0 else { return nil }
                rest.removeFirst()
            }
            return bang + "/" + rest.joined(separator: "/") + slash
        }.joined(separator: "\n")
    }

    private static func git(_ args: [String], _ at: URL, _ env: [String: String]) async -> String? {
        guard let ran = await Git.run(args, in: at, env: env, filters: []), ran.status == 0 else { return nil }
        return ran.output
    }
}
