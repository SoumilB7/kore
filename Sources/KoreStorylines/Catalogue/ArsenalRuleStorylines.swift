import Foundation
import KoreCore
import KoreLink
import KoreUI
import src

/// The helper's ground rule (the owner via Kore-main, 2026-12-03): a chat opens a helper with a
/// first message; the helper's CLI reads "If anything is unclear, … ask before doing it." in front
/// of it, while its tab shows only what a wrote, tagged as from a. A later send reads it again; no
/// caller leaves it out.
final class ArsenalHelperRule: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    @MainActor private final class Helper {
        var short = ""
    }

    @MainActor private static func helper(_ story: StoryContext, _ short: String) -> Chat? {
        story.app.workspace?.tabs.compactMap(\.chat).first { String($0.id.uuidString.prefix(8)).lowercased() == short }
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kahr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let made = Helper()
        let tags = { (story: StoryContext) in Self.helper(story, made.short)?.storySenderTags ?? [] }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in
                let cast = AgentCast.of(story)
                cast.directory = directory
                let a = try story.activeChat()
                cast.chats["a"] = a
                AgentChannel.directory = directory
                AgentGrants.stopAll()
                Arsenal.shared.setAllowed(true)
                a.storySetMode(codex ? "fullAccess" : "default")
                Arsenal.shared.choose(.drive, a)
            },
            SendTo("a", "hello"), TurnsDone("a", 1),
            ArsenalTabGroups.MCP(what: "a helper with a first message", lines: {
                [ArsenalReach.call(2, "kore_new_chat", #"{"text":"Clear out the old backups folder"}"#)]
            }) { replies, _ in
                made.short = ArsenalTabGroups.data(replies[2])["short"] as? String ?? ""
                return !made.short.isEmpty
            },
            Expect("its CLI read the rule first; its tab shows a's words, tagged", timeout: .seconds(20), found: { story in "\(tags(story).map { ($0.shown, $0.text) })" }) { story in
                guard let first = tags(story).first else { return false }
                return first.text == HelperRule.line + "\n\nClear out the old backups folder" && first.shown == "Clear out the old backups folder"
            },
            Expect("its answer in", timeout: .seconds(20)) { story in Self.helper(story, made.short)?.isBusy == false },
            Snapshot("helper-rule-hidden"),
            // A later send: the rule again, even asked to leave it out (no opt-out).
            ArsenalTabGroups.MCP(what: "a send asking for no rule", lines: {
                [ArsenalReach.call(2, "kore_send", #"{"chat":"\#(made.short)","text":"Only the logs","rules":false}"#)]
            }) { replies, _ in !ArsenalReach.text(replies[2]).error },
            Expect("the rule in front again, its tab shows a's words", timeout: .seconds(20), found: { story in "\(tags(story).map(\.text))" }) { story in
                tags(story).count == 2 && tags(story).last?.text == HelperRule.line + "\n\nOnly the logs" && tags(story).last?.shown == "Only the logs"
            },
        ]
    }
}
