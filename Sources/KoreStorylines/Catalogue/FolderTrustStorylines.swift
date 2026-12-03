import AppKit
import Foundation
import KoreUI
import src

// Folder trust (the owner, 2026-12-03, from the file audit's M3 and M4): a folder new to Kore asks
// once, Trust or Restricted. A restricted folder's chats still work, without what the folder says
// to run: Claude's project hooks among it. One quiet line in the title row trusts it later.

/// A new folder with a SessionStart hook in `.claude/settings.json`: the card; Restricted; a chat
/// there works and the hook doesn't run; "Restricted · Trust" asks again; Trust; the next chat's
/// launch runs it (Claude). Codex runs none of Claude's hooks either way; its launches are told
/// the same trust.
final class FolderTrustAsked: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("OK"), CLIScript.reply("OK")]) }

    static let hook = #"{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo ran >> hook-ran.txt"}]}]}}"#

    @MainActor static func marker(_ story: StoryContext) -> URL { story.folder.appendingPathComponent("hook-ran.txt") }

    override func steps() -> [any Step] {
        [
            Do("a folder new to Kore, its .claude/settings.json with a SessionStart hook") { story in
                let settings = story.folder.appendingPathComponent(".claude/settings.json")
                try FileManager.default.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Self.hook.write(to: settings, atomically: true, encoding: .utf8)
                // This run's own record, a window that asks: as Kore on a real folder.
                let before = FolderTrust.shared
                FolderTrust.shared = FolderTrust(file: story.outputs.appendingPathComponent("folder-trust.json"))
                StorylineSeams.asksFolderTrust = true
                story.atFinish {
                    FolderTrust.shared = before
                    StorylineSeams.asksFolderTrust = nil
                }
            },
            UseScript(Self.script),
            OpenFolder(),
            WaitForElement(.id(StoryID.Ask.card)),
            Snapshot("folder-trust-card"),
            Press(.id(StoryID.Ask.choice("Restricted"))),
            Expect("kept as restricted in Kore's own record, 0600", found: { story in
                let mode = (try? FileManager.default.attributesOfItem(atPath: FolderTrust.shared.file.path)[.posixPermissions] as? Int).map { String($0, radix: 8) }
                return "\(FolderTrust.shared.state(story.folder).map(\.rawValue) ?? "undecided"), mode \(mode ?? "none")"
            }) { story in
                let mode = try? FileManager.default.attributesOfItem(atPath: FolderTrust.shared.file.path)[.posixPermissions] as? Int
                return FolderTrust.shared.state(story.folder) == .restricted && mode == 0o600
            },
            WaitForElement(.id(StoryID.Titlebar.trust)),
            Snapshot("folder-trust-restricted"),
            StartChat(),
            Send("Say hello"),
            TurnFinished(1),
            Expect("the chat worked, its launch restricted, and the hook didn't run", found: { story in
                "launches \(ScriptedWorld.shared.launches.map(\.restricted)), marker \(FileManager.default.fileExists(atPath: Self.marker(story).path))"
            }) { story in
                ScriptedWorld.shared.launches.last?.restricted == true && !FileManager.default.fileExists(atPath: Self.marker(story).path)
            },
            Press(.id(StoryID.Titlebar.trust)),
            WaitForElement(.id(StoryID.Ask.card)),
            Press(.id(StoryID.Ask.choice("Trust"))),
            Expect("trusted") { story in FolderTrust.shared.state(story.folder) == .trusted },
            ExpectElement(.id(StoryID.Titlebar.trust), .absent),
            CastChat("b"),
            SendTo("b", "Say hello again"),
            TurnsDone("b", 1),
            Expect("the next launch trusted: Claude's runs the hook, Codex's runs none of Claude's", found: { story in
                let text = (try? String(contentsOf: Self.marker(story), encoding: .utf8)) ?? "none"
                return "launches \(ScriptedWorld.shared.launches.map(\.restricted)), marker \(text.trimmingCharacters(in: .whitespacesAndNewlines))"
            }) { story in
                guard ScriptedWorld.shared.launches.last?.restricted == false else { return false }
                let ran = FileManager.default.fileExists(atPath: Self.marker(story).path)
                return story.variant == .codex ? !ran : ran
            },
        ]
    }
}
