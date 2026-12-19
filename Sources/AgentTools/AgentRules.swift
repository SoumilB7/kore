import Foundation

package enum AgentRules {
    package struct Rule: Codable, Equatable, Sendable {
        package var rule: String
        package var provider: String
        package var chat: String?
        package var by: String
        package var byChat: String
        package var tier: String
        package var at: Int64
        package var existed: Bool?
        package var lapsed: Bool?
        package var revoked: Bool?

        package init(rule: String, provider: String, chat: String? = nil, by: String, byChat: String, tier: String, at: Int64, existed: Bool? = nil) {
            (self.rule, self.provider, self.chat, self.by, self.byChat, self.tier, self.at, self.existed) =
                (rule, provider, chat, by, byChat, tier, at, existed)
        }

        package var live: Bool { revoked != true && lapsed != true }
    }

    static let tiers = ["off", "watch", "own", "drive", "device", "full"]
    static func rank(_ tier: String?) -> Int { tier.flatMap { tiers.firstIndex(of: $0) } ?? 0 }

    static let most = 200

    package static func file(folder: String) -> URL {
        URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude/kore-agent-rules.json")
    }

    static func state(_ home: URL) -> URL { home.appendingPathComponent("agent-rules.json") }

    struct Record: Codable {
        var rules: [Rule] = []
        var folders: [String]?
    }

    static func read(_ url: URL) -> Record {
        guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(Record.self, from: data) else { return Record() }
        return record
    }

    static func write(_ record: Record, _ url: URL, settings: Set<String> = []) throws {
        var kept = record
        while kept.rules.count > most {
            let spent = kept.rules.firstIndex { $0.revoked == true && !settings.contains($0.rule) }
            guard let old = spent ?? kept.rules.firstIndex(where: { $0.revoked != true }) else { break }
            kept.rules.remove(at: old)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(kept).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    package static func claude(folder: String) -> [Rule] { read(file(folder: folder)).rules }

    static func settingsFile(_ folder: String) -> URL {
        URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude/settings.local.json")
    }

    static func write(_ record: Record, folder: String) throws {
        try write(record, file(folder: folder), settings: Set(KoreAlwaysRule.bashRules(in: settingsFile(folder).path)))
    }

    package static func codex(chat: String, home: URL?) -> [Rule] {
        guard let home else { return [] }
        return read(state(home)).rules.filter { $0.chat == chat }
    }

    package static func listed(provider: String, folder: String, chat: String, home: URL?) -> [Rule] {
        provider == "codex" ? codex(chat: chat, home: home) : claude(folder: folder)
    }

    package static func has(folder: String) -> Bool { FileManager.default.fileExists(atPath: file(folder: folder).path) }

    package static func keep(_ rule: Rule, folder: String, home: URL?) throws {
        if rule.provider == "codex" {
            guard let home else { return }
            var record = read(state(home))
            record.rules.removeAll { $0.rule == rule.rule && $0.chat == rule.chat }
            record.rules.append(rule)
            try write(record, state(home))
            return
        }
        var record = read(file(folder: folder))
        var rule = rule
        if let before = record.rules.last(where: { $0.rule == rule.rule }) { rule.existed = before.existed }
        record.rules.removeAll { $0.rule == rule.rule }
        record.rules.append(rule)
        try write(record, folder: folder)
        guard let home else { return }
        var index = read(state(home))
        let path = URL(fileURLWithPath: folder).standardizedFileURL.path
        if !(index.folders ?? []).contains(path) {
            index.folders = (index.folders ?? []) + [path]
            try write(index, state(home))
        }
    }

    package static func revoke(_ rule: String, provider: String, folder: String, chat: String, home: URL?) throws {
        if provider == "codex" {
            guard let home else { return }
            var record = read(state(home))
            for index in record.rules.indices where record.rules[index].rule == rule && record.rules[index].chat == chat {
                record.rules[index].revoked = true
            }
            try write(record, state(home))
            return
        }
        var record = read(file(folder: folder))
        guard let index = record.rules.lastIndex(where: { $0.rule == rule }) else { return }
        record.rules[index].revoked = true
        try write(record, folder: folder)
        if record.rules[index].existed != true { try dropSetting(rule, folder: folder) }
    }

    static func dropSetting(_ rule: String, folder: String) throws {
        let file = settingsFile(folder)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        guard let data = FileManager.default.contents(atPath: file.path) else { throw CocoaError(.fileReadNoPermission, userInfo: [NSFilePathErrorKey: file.path]) }
        guard !data.isEmpty else { return }
        guard var settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file.path])
        }
        guard var permissions = settings["permissions"] as? [String: Any], let allow = permissions["allow"] as? [Any] else { return }
        let entry = "Bash(\(rule))"
        let kept = allow.filter { ($0 as? String) != entry }
        guard kept.count != allow.count else { return }
        permissions["allow"] = kept
        settings["permissions"] = permissions
        let out = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: file, options: .atomic)
    }

    package static func settingHas(_ rule: String, folder: String) -> Bool {
        KoreAlwaysRule.bashRules(in: settingsFile(folder).path).contains(rule)
    }

    @discardableResult
    package static func lapse(byChat: String, tier: String?, home: URL?) -> Bool {
        guard let home else { return false }
        let now = rank(tier ?? "off")
        var index = read(state(home))
        func mark(_ rules: inout [Rule]) -> Bool {
            var changed = false
            for i in rules.indices where rules[i].byChat == byChat && rules[i].lapsed != true && now < rank(rules[i].tier) {
                rules[i].lapsed = true
                changed = true
            }
            return changed
        }
        var any = false
        if mark(&index.rules), (try? write(index, state(home))) != nil { any = true }
        for folder in index.folders ?? [] {
            var record = read(file(folder: folder))
            if mark(&record.rules), (try? write(record, folder: folder)) != nil { any = true }
        }
        return any
    }

    package static func match(_ command: String, in rules: [Rule]) -> Rule? {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = KoreAskList.parts(line).map { $0.text.trimmingCharacters(in: .whitespaces) }
        return rules.last { $0.rule == line || parts.contains($0.rule) }
    }

    package static func recheck(
        _ command: String, rule: Rule, cwd: String?, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if rule.revoked == true { return "You took back the Always rule \(rule.by) kept." }
        if rule.lapsed == true { return "\(rule.by) kept this Always rule at a tier it no longer has." }
        if KoreAlwaysRule.critical(command, cwd: cwd, environment: environment) || KoreAlwaysRule.harms(command, cwd: cwd, environment: environment) {
            return "An agent's Always rule matched, but this removes or overwrites the working folder or one above it, a home folder, a system path or a disk."
        }
        if KoreAlwaysRule.unseenRemoval(command, cwd: cwd, environment: environment) {
            return "An agent's Always rule matched, but Kore can't tell what this removes."
        }
        return nil
    }

    static func hookReason(_ command: String, folder: String, cwd: String?, environment: [String: String]) -> String? {
        guard let rule = match(command, in: claude(folder: folder)) else { return nil }
        return recheck(command, rule: rule, cwd: cwd ?? folder, environment: environment)
    }

    package static func argument(_ folder: String) -> String { Data(folder.utf8).base64EncodedString() }
    package static func folder(argument: String) -> String? { Data(base64Encoded: argument).flatMap { String(data: $0, encoding: .utf8) } }
    package static let flag = "--agent-rules"
}
