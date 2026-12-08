import Foundation

/// Always rules another chat's agent kept (Edge Cases FC1-3, 0.3.14): who kept each, at what
/// Arsenal tier and when, so the owner sees them in Arsenal's popup and takes them back, and each
/// later match is checked again.
///
/// - Claude's: the CLI keeps the rule in the folder's `.claude/settings.local.json`; Kore's record
///   is beside it, in `.claude/kore-agent-rules.json`, and the settings file is only touched by a
///   Revoke (its `Bash(<rule>)` entry, when the agent's Always put it there). Kore's pretool hook
///   (`--agent-rules <folder>`) asks again when a Bash call such a rule matches is a critical
///   removal, removes what Kore can't tell, harms a critical path, or the agent's tier has
///   dropped since, or the rule was taken back.
/// - Codex's: Codex keeps nothing for Kore to read, so Kore answers the card once and keeps the
///   rule for that chat in its own state (`home`); the chat's later cards for that line are
///   allowed by Kore after the same checks.
///
/// Every rule an agent keeps is the one line it was shown (never a wildcard); a record lists its
/// rules newest last.
package enum AgentRules {
    package struct Rule: Codable, Equatable, Sendable {
        /// The line it allows.
        package var rule: String
        package var provider: String
        /// Codex's: the chat it's for (Claude's is the folder's).
        package var chat: String?
        /// Who kept it, as its chat's line says ("“Kore-main” (10ea5a9b) · Mac").
        package var by: String
        /// The agent's chat (its id), for its tier later.
        package var byChat: String
        /// The agent's Arsenal tier then (`ArsenalTier`'s raw value).
        package var tier: String
        /// When, in ms since 1970.
        package var at: Int64
        /// The settings had the rule already: a Revoke leaves them.
        package var existed: Bool?
        /// The agent's tier dropped below `tier` since.
        package var lapsed: Bool?
        /// Taken back by the owner: kept so the hook still asks while the CLI holds it.
        package var revoked: Bool?

        package init(rule: String, provider: String, chat: String? = nil, by: String, byChat: String, tier: String, at: Int64, existed: Bool? = nil) {
            (self.rule, self.provider, self.chat, self.by, self.byChat, self.tier, self.at, self.existed) =
                (rule, provider, chat, by, byChat, tier, at, existed)
        }

        /// Live: not taken back and its agent's tier not dropped.
        package var live: Bool { revoked != true && lapsed != true }
    }

    /// Tiers low to high, as `ArsenalTier`'s raw values (Off below them all).
    static let tiers = ["off", "watch", "own", "drive", "device", "full"]
    static func rank(_ tier: String?) -> Int { tier.flatMap { tiers.firstIndex(of: $0) } ?? 0 }

    /// Records kept at most per file: the oldest taken-back ones go first.
    static let most = 200

    // MARK: Files

    /// Claude's record in `folder`, beside its settings.
    package static func file(folder: String) -> URL {
        URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude/kore-agent-rules.json")
    }

    /// Kore's own state (`home`): Codex's rules and the folders with a Claude record.
    static func state(_ home: URL) -> URL { home.appendingPathComponent("agent-rules.json") }

    struct Record: Codable {
        var rules: [Rule] = []
        /// In Kore's state only: the folders with a Claude record.
        var folders: [String]?
    }

    static func read(_ url: URL) -> Record {
        guard let data = try? Data(contentsOf: url), let record = try? JSONDecoder().decode(Record.self, from: data) else { return Record() }
        return record
    }

    static func write(_ record: Record, _ url: URL) throws {
        var kept = record
        while kept.rules.count > most, let old = kept.rules.firstIndex(where: { $0.revoked == true }) ?? kept.rules.indices.first {
            kept.rules.remove(at: old)
        }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(kept).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Reading

    /// Claude's rules kept in `folder`.
    package static func claude(folder: String) -> [Rule] { read(file(folder: folder)).rules }

    /// Codex's rules kept for `chat`.
    package static func codex(chat: String, home: URL?) -> [Rule] {
        guard let home else { return [] }
        return read(state(home)).rules.filter { $0.chat == chat }
    }

    /// What a chat's Arsenal popup lists: Claude's in its folder, or Codex's for it.
    package static func listed(provider: String, folder: String, chat: String, home: URL?) -> [Rule] {
        provider == "codex" ? codex(chat: chat, home: home) : claude(folder: folder)
    }

    /// The folder has a Claude record: its chats run Kore's hook (`--agent-rules`).
    package static func has(folder: String) -> Bool { FileManager.default.fileExists(atPath: file(folder: folder).path) }

    // MARK: Keeping

    /// An agent's Always kept: Claude's in `folder`'s record (`existed`: the settings had it), the
    /// folder noted in `home`; Codex's in `home`. The same rule again takes the newer place.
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
        record.rules.removeAll { $0.rule == rule.rule }
        record.rules.append(rule)
        try write(record, file(folder: folder))
        guard let home else { return }
        var index = read(state(home))
        let path = URL(fileURLWithPath: folder).standardizedFileURL.path
        if !(index.folders ?? []).contains(path) {
            index.folders = (index.folders ?? []) + [path]
            try write(index, state(home))
        }
    }

    /// The owner's Revoke: marked taken back; Claude's settings lose its `Bash(<rule>)` entry
    /// unless they had it before the agent's Always.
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
        try write(record, file(folder: folder))
        if record.rules[index].existed != true { try dropSetting(rule, folder: folder) }
    }

    /// Takes `Bash(<rule>)` out of the folder's `.claude/settings.local.json`; the file's other
    /// settings and rules stay. Nothing when it isn't there.
    static func dropSetting(_ rule: String, folder: String) throws {
        let file = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude/settings.local.json")
        guard let data = FileManager.default.contents(atPath: file.path), !data.isEmpty,
            var settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            var permissions = settings["permissions"] as? [String: Any], let allow = permissions["allow"] as? [Any]
        else { return }
        let entry = "Bash(\(rule))"
        let kept = allow.filter { ($0 as? String) != entry }
        guard kept.count != allow.count else { return }
        permissions["allow"] = kept
        settings["permissions"] = permissions
        let out = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try out.write(to: file, options: .atomic)
    }

    /// `settings.local.json` in `folder` allows `Bash(<rule>)` already.
    package static func settingHas(_ rule: String, folder: String) -> Bool {
        let file = URL(fileURLWithPath: folder, isDirectory: true).appendingPathComponent(".claude/settings.local.json")
        return KoreAlwaysRule.bashRules(in: file.path).contains(rule)
    }

    /// `byChat`'s tier is `tier` now: its rules kept at a higher one lapse, in every folder with a
    /// record (`home`'s list) and Codex's. Once lapsed, a rule stays so (the owner gives again).
    /// Whether any did.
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
        if mark(&index.rules) {
            try? write(index, state(home))
            any = true
        }
        for folder in index.folders ?? [] {
            var record = read(file(folder: folder))
            if mark(&record.rules) {
                try? write(record, file(folder: folder))
                any = true
            }
        }
        return any
    }

    // MARK: Each later match

    /// The rule of `rules` that allows `command` (the whole line, or one part of it as the CLI
    /// splits a line), if any.
    package static func match(_ command: String, in rules: [Rule]) -> Rule? {
        let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = KoreAskList.parts(line).map { $0.text.trimmingCharacters(in: .whitespaces) }
        return rules.last { $0.rule == line || parts.contains($0.rule) }
    }

    /// Why a call an agent's rule allows is asked about again, or nil: the rule was taken back,
    /// its agent's tier dropped, or the line is critical, harms a critical path, or removes what
    /// Kore can't tell.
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

    /// The hook's check: a Bash call in a folder with a record, matched by an agent's rule there.
    package static func hookReason(_ command: String, folder: String, cwd: String?, environment: [String: String]) -> String? {
        guard let rule = match(command, in: claude(folder: folder)) else { return nil }
        return recheck(command, rule: rule, cwd: cwd ?? folder, environment: environment)
    }

    /// The hook line's argument for a folder, and back.
    package static func argument(_ folder: String) -> String { Data(folder.utf8).base64EncodedString() }
    package static func folder(argument: String) -> String? { Data(base64Encoded: argument).flatMap { String(data: $0, encoding: .utf8) } }
    package static let flag = "--agent-rules"
}
