import Foundation

public enum ClaudeAskSettings {
    public struct Refusal: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    public static func file(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".claude/settings.json")
    }

    public static func file(environment: [String: String], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        if let dir = environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty {
            return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("settings.json")
        }
        return file(home: home)
    }

    public static func installed(_ file: URL) -> Bool {
        guard let settings = try? read(file) else { return false }
        return entries(settings).contains(where: isKore)
    }

    public static func install(_ file: URL, command: String) throws {
        var settings = try read(file)
        guard !entries(settings).contains(where: isKore) else { return }
        var hooks = settings["hooks"] as? [String: Any] ?? [:]
        var pre = hooks["PreToolUse"] as? [Any] ?? []
        pre.append(["matcher": "Bash", "hooks": [["type": "command", "command": command]]])
        hooks["PreToolUse"] = pre
        settings["hooks"] = hooks
        try write(settings, to: file)
    }

    public static func remove(_ file: URL) throws {
        var settings = try read(file)
        guard var hooks = settings["hooks"] as? [String: Any], let pre = hooks["PreToolUse"] as? [Any],
            pre.contains(where: { ($0 as? [String: Any]).map(isKore) ?? false })
        else { return }
        let kept = pre.filter { !(($0 as? [String: Any]).map(isKore) ?? false) }
        if kept.isEmpty { hooks["PreToolUse"] = nil } else { hooks["PreToolUse"] = kept }
        if hooks.isEmpty { settings["hooks"] = nil } else { settings["hooks"] = hooks }
        try write(settings, to: file)
    }

    static func read(_ file: URL) throws -> [String: Any] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw Refusal(description: "\(file.path) isn't a JSON object: Kore left it as it is.")
        }
        return object
    }

    static func write(_ settings: [String: Any], to link: URL) throws {
        let file = link.resolvingSymlinksInPath()
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard (try? JSONSerialization.jsonObject(with: data)) is [String: Any] else {
            throw Refusal(description: "Kore couldn't write valid settings: \(file.path) is unchanged.")
        }
        let manager = FileManager.default
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let backup = file.appendingPathExtension("kore-backup")
        if manager.fileExists(atPath: file.path), !manager.fileExists(atPath: backup.path) {
            try manager.copyItem(at: file, to: backup)
        }
        try (data + Data("\n".utf8)).write(to: file, options: .atomic)
    }

    static func entries(_ settings: [String: Any]) -> [[String: Any]] {
        ((settings["hooks"] as? [String: Any])?["PreToolUse"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
    }

    static func isKore(_ entry: [String: Any]) -> Bool {
        (entry["hooks"] as? [Any] ?? []).contains { hook in
            guard let command = (hook as? [String: Any])?["command"] as? String else { return false }
            return command.hasSuffix(" hook pretool") && (command.contains("/kore'") || command.contains("/kore-command'"))
        }
    }
}
