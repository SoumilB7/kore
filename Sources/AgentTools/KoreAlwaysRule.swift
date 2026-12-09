import Foundation

package enum KoreAlwaysRule {
    package static func rule(for command: String, cwd: String?, suggested: [String] = []) -> String? {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, !critical(line, cwd: cwd) else { return nil }
        if KoreAskList.pipesDownloadToShell(line) { return line }
        let judged = KoreAskList.judged(line, cwd: cwd, environment: ProcessInfo.processInfo.environment)
        let segments = judged.map { $0.segment.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let risky = judged.first { $0.why != nil }.map { $0.segment.trimmingCharacters(in: .whitespaces) } ?? segments.first ?? line
        let kind = kind(of: risky)
        guard kind.contains("*") else { return kind }
        return suggested.first { theirs in
            let text = theirs.hasSuffix(":*") ? String(theirs.dropLast(2)) + " *" : theirs
            return theirs.contains("*") && covers(theirs, line) && covers(kind, text)
        } ?? kind
    }

    package static func shown(_ rule: String) -> String {
        var text = rule.hasSuffix(":*") ? String(rule.dropLast(2)) + " *" : rule
        if text.hasSuffix(" *") { text = String(text.dropLast()) + "…" }
        return text.replacingOccurrences(of: "*", with: "…")
    }

    static func kind(of segment: String) -> String {
        let tokens = rawWords(segment)
        guard !tokens.isEmpty else { return segment }
        var index = 0
        while index < tokens.count, isAssignment(tokens[index]) { index += 1 }
        guard index < tokens.count else { return segment }
        let sudo = KoreAskList.basename(unquoted(tokens[index])) == "sudo"
        if sudo {
            index += 1
            while index < tokens.count, tokens[index].hasPrefix("-") {
                let flag = tokens[index]
                index += 1
                if flag == "--" { break }
                if KoreAskList.sudoOptionsWithArgument.contains(flag), index < tokens.count { index += 1 }
            }
        }
        guard index < tokens.count else { return segment }
        let program = KoreAskList.basename(unquoted(tokens[index]))
        index += 1
        if ["rm", "rmdir", "unlink"].contains(program) {
            while index < tokens.count, tokens[index].hasPrefix("-") { index += 1 }
            let targets = Array(tokens[index...])
            guard targets.count == 1, let slash = targets[0].lastIndex(of: "/"), targets[0].index(after: slash) != targets[0].endIndex else {
                return segment
            }
            if tooHigh(String(targets[0][..<slash])) { return segment }
            let head = tokens[..<index].joined(separator: " ")
            return head + " " + targets[0][...slash] + "*"
        }
        if runsOthers(program) || writesFiles.contains(program) { return segment }
        if !sudo && fileTaking.contains(program) { return segment }
        if program == KoreAskList.keychainTool {
            while index < tokens.count, tokens[index].hasPrefix("-") { index += tokens[index] == "-p" ? 2 : 1 }
            index = min(index, tokens.count)
        }
        if index < tokens.count, !fileTaking.contains(program), isSubcommand(tokens[index]) { index += 1 }
        guard index < tokens.count else { return tokens.joined(separator: " ") + " *" }
        return tokens[..<index].joined(separator: " ") + " *"
    }

    static func tooHigh(_ folder: String) -> Bool {
        let bare = unquoted(folder)
        if bare.isEmpty || bare == "." || bare == "~" || bare.hasPrefix("~") && !bare.contains("/") { return true }
        if bare.split(separator: "/").contains("..") || KoreAskList.isGlob(bare) { return true }
        if ["$HOME", "${HOME}"].contains(bare) { return true }
        let home = ProcessInfo.processInfo.environment["HOME"].flatMap { $0.isEmpty ? nil : ["HOME": $0] } ?? [:]
        guard let path = KoreAskList.resolve(bare, known: home, here: nil) else { return false }
        return KoreAskList.pathReason(path, home: home["HOME"]) != nil
    }

    static func runsOthers(_ program: String) -> Bool {
        if program.hasPrefix("python") || program.hasPrefix("pip") && program.count <= 4 { return true }
        return KoreAskList.shells.contains(program) || [
            "env", "xargs", "su", "sudo", "doas", "eval", "exec", "nohup", "timeout", "nice", "command", "builtin", "time", "find",
            "perl", "ruby", "node", "osascript", "awk", "gawk", "php", "lua", "deno", "bun", "vi", "vim", "nvim", "less", "ssh",
            "chroot", "watch", "script", "source", ".",
        ].contains(program)
    }

    static let writesFiles: Set<String> = ["cp", "mv", "tee", "dd", "chmod", "chown", "chgrp", "ln", "install", "rsync", "truncate", "shred"]

    static let fileTaking: Set<String> = [
        "rm", "rmdir", "cat", "ls", "cp", "mv", "chmod", "chown", "chgrp", "touch", "mkdir", "kill", "killall", "pkill", "open",
        "echo", "head", "tail", "less", "more", "tee", "ln", "find", "grep", "sh", "bash", "zsh", "python", "python3", "node",
        "curl", "wget", "nano", "vi", "vim", "du", "df", "stat", "file", "xattr", "codesign", "spctl", "dd",
    ]

    static func isSubcommand(_ token: String) -> Bool {
        token.range(of: "^[a-z][a-z0-9-]*$", options: .regularExpression) != nil
    }

    static func isAssignment(_ token: String) -> Bool {
        token.range(of: "^[A-Za-z_][A-Za-z0-9_]*=", options: .regularExpression) != nil
    }

    static func unquoted(_ token: String) -> String { token.filter { $0 != "\"" && $0 != "'" && $0 != "\\" } }

    static func rawWords(_ segment: String) -> [String] {
        var words: [String] = []
        var current = ""
        var quote: Character?
        for character in segment {
            if let open = quote {
                current.append(character)
                if character == open { quote = nil }
            } else if character == "'" || character == "\"" {
                quote = character
                current.append(character)
            } else if character.isWhitespace {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    package static func critical(
        _ command: String, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        KoreAskList.judged(command, cwd: cwd, environment: environment).contains { $0.critical }
    }

    package static func unseenRemoval(
        _ command: String, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        KoreAskList.judged(command, cwd: cwd, environment: environment).contains { $0.unseen }
    }

    package static func harms(
        _ command: String, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        KoreAskList.judged(command, cwd: cwd, environment: environment).contains { $0.harms }
    }

    package static func covers(_ content: String, _ command: String) -> Bool {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if content == "*" { return true }
        var pattern = content
        if pattern.hasSuffix(":*") { pattern = String(pattern.dropLast(2)) + " *" }
        guard pattern.contains("*") else { return pattern == line }
        var regex = "^"
        var rest = Substring(pattern)
        if pattern.hasSuffix(" *") { rest = rest.dropLast(2) }
        regex += rest.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }
            .joined(separator: ".*")
        regex += pattern.hasSuffix(" *") ? "( .*)?$" : "$"
        return line.range(of: regex, options: .regularExpression) != nil
    }

    // Claude splits a compound shell line and matches allow rules per part, so each part needs its own rule.
    package static func allowed(
        _ command: String, by rules: [String], cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        guard !rules.isEmpty, !critical(command, cwd: cwd, environment: environment) else { return false }
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if rules.contains(where: { !$0.contains("*") && $0 == line } ) || rules.contains("*") { return true }
        if KoreAskList.pipesDownloadToShell(line) { return false }
        let risky = KoreAskList.judged(line, cwd: cwd, environment: environment).filter { $0.why != nil }
            .map { $0.segment.trimmingCharacters(in: .whitespaces) }
        guard !risky.isEmpty else { return false }
        return risky.allSatisfy { part in rules.contains { covers($0, part) && ($0 == part || !part.contains("..")) } }
    }

    package static func allowRules(projects: [String], configDirectory: String) -> [String] {
        var files = projects.flatMap { ["\($0)/.claude/settings.local.json", "\($0)/.claude/settings.json"] }
        files.append("\(configDirectory)/settings.json")
        var seen = Set<String>()
        return files.filter { seen.insert(URL(fileURLWithPath: $0).standardizedFileURL.path).inserted }.flatMap(bashRules)
    }

    // Claude's Auto honours narrow Bash(...) allow rules but strips broad ones like Bash(*), python:*, sudo *.
    package static func keep(_ rule: String, project: String) throws {
        let folder = URL(fileURLWithPath: project).appendingPathComponent(".claude", isDirectory: true)
        let file = folder.appendingPathComponent("settings.local.json")
        var settings: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file.path), !data.isEmpty {
            guard let read = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file.path])
            }
            settings = read
        }
        var permissions = settings["permissions"] as? [String: Any] ?? [:]
        var allow = permissions["allow"] as? [Any] ?? []
        let entry = "Bash(\(rule))"
        guard !allow.contains(where: { ($0 as? String) == entry }) else { return }
        allow.append(entry)
        permissions["allow"] = allow
        settings["permissions"] = permissions
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try data.write(to: file, options: .atomic)
    }

    static func bashRules(in file: String) -> [String] {
        guard let data = FileManager.default.contents(atPath: file),
            let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let allow = (settings["permissions"] as? [String: Any])?["allow"] as? [Any]
        else { return [] }
        return allow.compactMap { entry in
            guard let rule = (entry as? String)?.trimmingCharacters(in: .whitespaces) else { return nil }
            if rule == "Bash" { return "*" }
            guard rule.hasPrefix("Bash("), rule.hasSuffix(")") else { return nil }
            return String(rule.dropFirst(5).dropLast())
        }
    }
}
