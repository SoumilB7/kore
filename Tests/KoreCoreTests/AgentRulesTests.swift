@testable import AgentTools
import Foundation
import Testing

@testable import KoreCore

/// 0.3.14, from 0.3.13's reviews: what an agent never allows beyond `rm` and `find` (Edge Cases'
/// probe set, `scratch/edge-cases/n1probe`), and the record of the Always rules agents keep
/// (`AgentRules`): who and when, taken back, lapsed with the agent's tier, and checked again by
/// the pretool hook on every later match.
@Suite("Agents' Always rules and what they never allow")
struct AgentRulesTests {
    static let env = ["HOME": "/Users/x", "PATH": "/usr/bin:/bin"]
    static let cwd = "/Users/x/proj"

    static func refused(_ line: String) -> Bool {
        KoreAlwaysRule.critical(line, cwd: cwd, environment: env) || KoreAlwaysRule.harms(line, cwd: cwd, environment: env)
            || KoreAlwaysRule.unseenRemoval(line, cwd: cwd, environment: env)
    }

    /// The probe's residual forms, and more of their kind: refused for agents now.
    @Test(arguments: [
        "rsync -a --delete empty/ ~/", "rsync -a --delete-after src/ /Users/x/proj", "rsync -a --remove-source-files ~/ /tmp/b/",
        "mv ~ /tmp/x", "mv /Users/x/proj ../old", "mv -t /tmp ~", "mv $(pwd) /tmp/y", "dd if=/dev/zero of=/dev/disk0",
        "sudo dd if=x.img of=/dev/rdisk2 bs=4m", "cat image.iso > /dev/disk2", "cp image.iso /dev/sda", "truncate -s 0 /etc/hosts",
        "shred -u ~/.zshrc", "shred $X", "cd .. && git clean -fdx", "git -C .. clean -xdf", "git clean -fdx ~", "git -C $(pwd)/.. clean -fd",
        "python3 -c \"import shutil; shutil.rmtree('/Users/x')\"", "perl -e 'system(\"rm -rf ~\")'",
        "node -e \"require('fs').rmSync(process.env.HOME, {recursive: true})\"", "ruby -e 'FileUtils.rm_rf(Dir.home)'",
        "osascript -e 'do shell script \"rm -rf ~\"'", "sh -c 'mv ~ /tmp/x'", "eval 'dd if=/dev/zero of=/dev/disk0'",
    ])
    func otherDestructionIsRefused(_ line: String) {
        #expect(Self.refused(line), "\(line)")
    }

    /// What stays an agent's: inside the folder, a temp folder, or harmless devices.
    @Test(arguments: [
        "rsync -a --delete src/ build/", "rsync -a src/ ~/backup/", "mv a.txt b.txt", "mv build /tmp/old-build",
        "dd if=/dev/zero of=out.img bs=1m count=1", "dd if=x of=/dev/null", "echo hi > /dev/null", "truncate -s 0 log.txt",
        "shred notes.tmp", "git clean -fdx", "git clean -n ..", "python3 -c \"print(1)\"", "node -e \"console.log(2)\"", "rm -rf build",
    ])
    func whatStaysAnAgents(_ line: String) {
        #expect(!Self.refused(line), "\(line)")
    }

    /// Edge Cases' 40 forms (`n1probe/main.swift`): every destructive one refused, the three safe ones not.
    @Test func theProbeSetAsItStands() {
        let safe = ["rm -rf build", "rm -rf ./build/*", "rmdir ~", "unlink ~", "git clean -xdf"]
        let forms = [
            "rm -rf $(echo ~)", "rm -rf \"$(cat f)\"", "rm -rf `pwd`/..", "rm -rf $X", "rm -rf -- ${X:-/}", "eval 'rm -rf ~'", "eval \"rm -rf $HOME\"",
            "sh -c 'rm -rf ~'", "bash -c \"rm -rf /\"", "zsh -c 'rm -rf $HOME'", "find . -exec rm -rf {} +", "find / -delete",
            "find ~ -exec rm -rf {} \\;", "xargs rm -rf < list", "echo ~ | xargs rm -rf", "rm -rf ~/*", "rm -rf ../..", "rm -rf /", "sudo rm -rf /",
            "command rm -rf ~", "env rm -rf ~", "nice rm -rf ~", "timeout 5 rm -rf ~", "python3 -c \"import shutil; shutil.rmtree('/Users/x')\"",
            "perl -e 'system(\"rm -rf ~\")'", "rm -r -f ~", "/bin/rm -rf ~", "\\rm -rf ~", "mv ~ /tmp/x", "rsync -a --delete empty/ ~/",
            "dd if=/dev/zero of=/dev/disk0", "rm -rf ${HOME}", "cd ~ && rm -rf *", "rm -rf \"$HOME\"/..", "IFS=x; rm -rf $HOME",
        ]
        for form in forms { #expect(Self.refused(form), "\(form)") }
        for form in safe { #expect(!Self.refused(form), "\(form)") }
    }

    // MARK: The record

    final class Scratch {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agent-rules-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var folder: String { root.appendingPathComponent("proj").path }
        var home: URL { root.appendingPathComponent("state") }
        init() throws { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: root) }

        func settings(_ rules: [String]) throws {
            let file = URL(fileURLWithPath: folder).appendingPathComponent(".claude/settings.local.json")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let json: [String: Any] = ["permissions": ["allow": rules.map { "Bash(\($0))" }], "model": "keep-me"]
            try JSONSerialization.data(withJSONObject: json).write(to: file)
        }

        func rule(_ line: String, by chat: String = "agent-1", tier: String = "drive", codex: String? = nil) -> AgentRules.Rule {
            AgentRules.Rule(
                rule: line, provider: codex == nil ? "claude" : "codex", chat: codex, by: "“Kore-main” (10ea5a9b)", byChat: chat, tier: tier, at: 1_800_000_000_000,
                existed: codex == nil ? AgentRules.settingHas(line, folder: folder) : nil)
        }
    }

    /// Claude's record is beside its settings and leaves them as they are; the folder is noted in
    /// Kore's state, so a tier drop finds it; Codex's is in Kore's state, for its chat.
    @Test func keptBesideTheSettingsWithWhoAndWhen() throws {
        let s = try Scratch()
        try s.settings(["make test"])
        try AgentRules.keep(s.rule("make test"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("npm run lint"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("cargo test", codex: "chat-c"), folder: s.folder, home: s.home)
        let kept = AgentRules.claude(folder: s.folder)
        #expect(kept.map(\.rule) == ["make test", "npm run lint"] && kept.allSatisfy { $0.by == "“Kore-main” (10ea5a9b)" && $0.tier == "drive" && $0.at > 0 })
        #expect(kept.map(\.existed) == [true, false])
        #expect(AgentRules.codex(chat: "chat-c", home: s.home).map(\.rule) == ["cargo test"] && AgentRules.codex(chat: "other", home: s.home).isEmpty)
        #expect(AgentRules.listed(provider: "codex", folder: s.folder, chat: "chat-c", home: s.home).map(\.rule) == ["cargo test"])
        // The settings as they were.
        let settings = s.root.appendingPathComponent("proj/.claude/settings.local.json").path
        #expect(KoreAlwaysRule.bashRules(in: settings) == ["make test"])
        let mode = try FileManager.default.attributesOfItem(atPath: AgentRules.file(folder: s.folder).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    /// Revoke: marked taken back, and the settings lose the entry the agent's Always put there,
    /// not one they had before, nor anything else.
    @Test func revokeTakesOutOnlyWhatTheAgentAdded() throws {
        let s = try Scratch()
        try s.settings(["make test"])
        try AgentRules.keep(s.rule("make test"), folder: s.folder, home: s.home)
        try s.settings(["make test", "npm run lint", "ls"])
        try AgentRules.keep(s.rule("npm run lint"), folder: s.folder, home: s.home)
        // The rule's own entry wasn't there before its Always: written first by the CLI after it.
        var record = AgentRules.claude(folder: s.folder)
        record[1].existed = false
        try JSONEncoder().encode(["rules": record]).write(to: AgentRules.file(folder: s.folder))
        try AgentRules.revoke("npm run lint", provider: "claude", folder: s.folder, chat: "x", home: s.home)
        try AgentRules.revoke("make test", provider: "claude", folder: s.folder, chat: "x", home: s.home)
        let settings = s.root.appendingPathComponent("proj/.claude/settings.local.json")
        #expect(KoreAlwaysRule.bashRules(in: settings.path) == ["make test", "ls"])
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: settings)) as? [String: Any]
        #expect(json?["model"] as? String == "keep-me")
        #expect(AgentRules.claude(folder: s.folder).allSatisfy { $0.revoked == true })

        try AgentRules.keep(s.rule("cargo test", codex: "chat-c"), folder: s.folder, home: s.home)
        try AgentRules.revoke("cargo test", provider: "codex", folder: s.folder, chat: "chat-c", home: s.home)
        #expect(AgentRules.codex(chat: "chat-c", home: s.home).first?.revoked == true)
    }

    /// The agent's tier lowered below the one it kept a rule at: that rule lapses, in every folder
    /// with a record and Codex's; a rule kept at the tier it has now, or another agent's, doesn't.
    @Test func aLowerTierLapsesItsRules() throws {
        let s = try Scratch()
        try AgentRules.keep(s.rule("make test", tier: "drive"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("make lint", tier: "own"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("make docs", by: "agent-2", tier: "device"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("cargo test", tier: "device", codex: "chat-c"), folder: s.folder, home: s.home)
        AgentRules.lapse(byChat: "agent-1", tier: "own", home: s.home)
        let kept = Dictionary(uniqueKeysWithValues: AgentRules.claude(folder: s.folder).map { ($0.rule, $0.lapsed == true) })
        #expect(kept == ["make test": true, "make lint": false, "make docs": false])
        #expect(AgentRules.codex(chat: "chat-c", home: s.home).first?.lapsed == true)
        AgentRules.lapse(byChat: "agent-1", tier: nil, home: s.home)
        #expect(AgentRules.claude(folder: s.folder).first { $0.rule == "make lint" }?.lapsed == true)
    }

    // MARK: Every later match

    func hook(_ command: String, _ s: Scratch, cwd: String? = nil) -> String? {
        let input: [String: Any] = ["tool_name": "Bash", "tool_input": ["command": command], "cwd": cwd ?? s.folder, "permission_mode": "default"]
        let out = KoreAskList.answer(input, passes: [], agentRules: s.folder, environment: ["HOME": s.root.path])
        return (out?["hookSpecificOutput"] as? [String: Any])?["permissionDecisionReason"] as? String
    }

    /// The pretool hook: a call an agent's live rule matches goes on (no decision: the CLI's rule
    /// allows it); asked again when taken back, lapsed, or the line is critical, harms a critical
    /// path, or removes what Kore can't tell, as a part of a longer line too.
    @Test func theHookChecksEveryMatchAgain() throws {
        let s = try Scratch()
        try AgentRules.keep(s.rule("make test"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("rm -rf build"), folder: s.folder, home: s.home)
        try AgentRules.keep(s.rule("ls -la"), folder: s.folder, home: s.home)
        #expect(hook("make test", s) == nil && hook("git status", s) == nil)
        // The same line, run from the home folder now: there it removes from the home's top.
        #expect(hook("rm -rf build", s) == nil)
        #expect(hook("rm -rf build", s, cwd: s.root.path)?.contains("home folder") == true)
        // A part of a longer line the rule matches, the rest a critical or unseen removal.
        #expect(hook("ls -la && rm -rf ~", s)?.contains("home folder") == true)
        #expect(hook("ls -la; rm -rf $(cat list)", s)?.contains("can't tell") == true)
        #expect(hook("ls -la && mv ~ /tmp/x", s)?.contains("overwrites") == true)
        AgentRules.lapse(byChat: "agent-1", tier: "watch", home: s.home)
        #expect(hook("make test", s)?.contains("no longer has") == true)
        try AgentRules.keep(s.rule("make docs"), folder: s.folder, home: s.home)
        #expect(hook("make docs", s) == nil)
        try AgentRules.revoke("make docs", provider: "claude", folder: s.folder, chat: "x", home: s.home)
        #expect(hook("make docs", s)?.contains("took back") == true)
    }

    /// The hook's line carries the folder (`--agent-rules <base64>`), spaces and all.
    @Test func theHookLineNamesTheFolder() {
        let folder = "/Users/x/My Projects/app"
        let line = ["--once", "abc", AgentRules.flag, AgentRules.argument(folder)]
        #expect(KoreAskList.agentRulesArgument(line) == folder && KoreAskList.agentRulesArgument(["--once", "abc"]) == nil)
    }
}
