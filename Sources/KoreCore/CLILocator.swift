import Foundation

public enum CLILocator {
    public static let known: Set<String> = ["claude", "codex"]

    public struct Candidate: Equatable, Sendable {
        public let url: URL
        public let source: String
        let inBinFolder: Bool
    }

    public struct Places: Sendable {
        public var home: URL
        public var path: [String]
        public var chosen: URL?
        public var system: [String]
        public var applications: [URL]

        public init(home: URL, path: [String], chosen: URL? = nil, system: [String]? = nil, applications: [URL]? = nil) {
            self.home = home
            self.path = path
            self.chosen = chosen
            self.system = system ?? ["/opt/homebrew/bin", "/usr/local/bin"]
            self.applications = applications ?? [URL(fileURLWithPath: "/Applications"), home.appendingPathComponent("Applications")]
        }
    }

    public static func candidates(_ name: String, in places: Places) -> [Candidate] {
        guard known.contains(name) else { return [] }
        let files = FileManager.default
        let claude = name == "claude"
        let home = places.home.path
        var found: [Candidate] = []
        var seen = Set<String>()

        func add(_ path: String, _ source: String, bin: Bool = false) {
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
                files.isExecutableFile(atPath: path), seen.insert(real(path)).inserted
            else { return }
            found.append(Candidate(url: URL(fileURLWithPath: path), source: source, inBinFolder: bin))
        }
        func binFolder(_ dir: String, _ source: String) {
            add(dir + "/" + name, source, bin: true)
            if claude {
                let prefix = (dir as NSString).deletingLastPathComponent
                add(prefix + "/lib/node_modules/@anthropic-ai/claude-code/bin/claude.exe", source)
            }
        }

        if let chosen = places.chosen { add(chosen.path, "chosen") }
        for dir in places.path where !dir.isEmpty { binFolder(dir, "path") }
        binFolder(home + "/.local/bin", "local-bin")
        for dir in places.system { binFolder(dir, "homebrew") }
        if claude {
            let versions = home + "/.local/share/claude/versions"
            for entry in newestFirst(listing(versions), after: "") {
                add(versions + "/" + entry, "native")
                add(versions + "/" + entry + "/claude", "native")
            }
            add(home + "/.claude/local/claude", "native-local")
        } else {
            add(home + "/.codex/packages/standalone/current/bin/codex", "standalone")
        }
        let nvm = home + "/.nvm/versions/node"
        for version in newestFirst(listing(nvm), after: "v") { binFolder(nvm + "/" + version + "/bin", "nvm") }
        binFolder(home + "/.volta/bin", "volta")
        binFolder(home + "/.asdf/shims", "asdf")
        binFolder(home + "/Library/pnpm", "pnpm")
        binFolder(home + "/.bun/bin", "bun")
        binFolder(home + "/.npm-global/bin", "npm-global")
        // The volume ignores case and Contents/MacOS/Claude is the desktop app, not the CLI: match names exactly.
        let bundle = claude ? "Claude.app" : "Codex.app"
        let names = claude ? ["claude", "claude-code"] : ["codex"]
        for root in places.applications {
            for part in ["Contents/Resources", "Contents/MacOS"] {
                let dir = root.appendingPathComponent(bundle).path + "/" + part
                let entries = Set(listing(dir))
                for binary in names where entries.contains(binary) { add(dir + "/" + binary, "app") }
            }
        }
        let prefix = claude ? "anthropic.claude-code-" : "openai.chatgpt-"
        let inside =
            claude
            ? ["resources/native-binary/claude", "resources/native-binaries/darwin-arm64/claude", "resources/native-binaries/darwin-x64/claude"]
            : ["bin/macos-aarch64/codex", "bin/macos-x86_64/codex"]
        for (folder, source) in [(".vscode/extensions", "vscode"), (".cursor/extensions", "cursor"), (".windsurf/extensions", "windsurf")] {
            let root = home + "/" + folder
            for ext in newestFirst(listing(root).filter { $0.hasPrefix(prefix) }, after: prefix) {
                for path in inside { add(root + "/" + ext + "/" + path, source) }
            }
        }
        return found
    }

    private static func listing(_ dir: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { !$0.hasPrefix(".") }
    }

    static func newestFirst(_ names: [String], after prefix: String) -> [String] {
        names.sorted { lhs, rhs in
            let a = version(lhs, after: prefix), b = version(rhs, after: prefix)
            return a == b ? lhs > rhs : b.lexicographicallyPrecedes(a)
        }
    }

    static func version(_ name: String, after prefix: String) -> [Int] {
        let rest = name.hasPrefix(prefix) ? name.dropFirst(prefix.count) : Substring(name)
        let digits = rest.prefix { $0.isNumber || $0 == "." }
        return digits.split(separator: ".").map { Int($0) ?? 0 }
    }

    private static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
