import Foundation
import KoreCore
import KoreLink
import KoreUI
import src
import KoreModel

/// Any tab group folds and opens from a chat (the owner via Kore-main, 2026-12-04: "the ability to
/// minimize and expand the groups"): the user's own group "Mine", its tab in front, folds from
/// a's kore_arrange with no ask, at Arsenal's lowest acting tier; the tab in front stays shown and
/// nothing of the group changes. Renaming it still needs the user's ask. `kore group open` opens it.
final class ArsenalFoldUsersGroup: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kafg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        final class Users: @unchecked Sendable { var group: UUID?; var front: UUID? }
        let users = Users()
        /// Mine as it is: name, maker, fold, members; and whether its tab is still in front.
        let mine: @MainActor @Sendable (StoryContext) -> String = { story in
            guard let w = story.app.workspace, let id = users.group, let group = w.tabGroups.group(id) else { return "gone" }
            let tabs = w.members(of: id).map(\.id.uuidString).joined(separator: " ")
            return "\(group.name) \(group.madeBy ?? "user") \(group.folded ? "folded" : "open") \(tabs) front:\(w.activeTab.id == users.front)"
        }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at its lowest acting tier") { story in
                let cast = AgentCast.of(story)
                cast.directory = directory
                let a = try story.activeChat()
                cast.chats["a"] = a
                AgentChannel.directory = directory
                AgentGrants.stopAll()
                Arsenal.shared.setAllowed(true)
                a.storySetMode(codex ? "fullAccess" : "default")
                Arsenal.shared.choose(.own, a)
            },
            SendTo("a", "hello"), TurnsDone("a", 1),
            Do("the user's own group, Mine, its first tab in front") { story in
                users.group = try usersGroup(story)
                guard let w = story.app.workspace, let id = users.group, let first = w.members(of: id).first else { throw StoryFailure.other("no Mine") }
                w.storySelect(first)
                users.front = first.id
            },
            Expect("Mine open, its tab in front", found: mine) { story in mine(story).hasSuffix("open \(Self.tabs(story, users.group)) front:true") },

            ArsenalTabGroups.MCP(what: "fold Mine, no ask", lines: { [ArsenalReach.call(2, "kore_arrange", #"{"group":"Mine","fold":true}"#)] }) { replies, _ in
                let said = ArsenalReach.text(replies[2])
                return !said.error && said.text.contains("[Mine, folded:")
            },
            Expect("Mine folded, all else as it was, its tab still in front", found: mine) { story in
                mine(story) == "Mine user folded \(Self.tabs(story, users.group)) front:true"
            },
            Snapshot("users-group-folded"),

            ArsenalTabGroups.MCP(what: "rename Mine, no ask: refused", lines: { [ArsenalReach.call(2, "kore_arrange", #"{"group":"Mine","name":"Theirs"}"#)] }) { replies, _ in
                let said = ArsenalReach.text(replies[2])
                return said.error && said.text.contains("is the user's group")
            },
            KoreAs(["group", "open", "Mine"], .chat("a"), "Mine opened from the CLI") { status, out, _ in status == 0 && out.contains("[Mine:") },
            Expect("Mine open again, as it was, its tab in front", found: mine) { story in
                mine(story) == "Mine user open \(Self.tabs(story, users.group)) front:true"
            },
        ]
    }

    @MainActor private static func tabs(_ story: StoryContext, _ group: UUID?) -> String {
        guard let w = story.app.workspace, let group else { return "" }
        return w.members(of: group).map(\.id.uuidString).joined(separator: " ")
    }
}

