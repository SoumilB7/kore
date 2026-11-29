import AgentTools
import Foundation
import KoreCore
import KoreLink
import KoreUI
import src

/// Archive through Arsenal (the owner via Kore-main, 2026-12-01): a chat opens a helper, takes its
/// answer, and at Act limited archives it: its tab closes and History archives it. The user's own
/// chat stays out of Act limited's reach. Put back, the helper is in History again, not opened.
final class ArsenalArchiveHelper: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    /// The CLIs' archives, as the seam records them (a scripted Codex has no app server).
    @MainActor private final class Archived {
        var calls: [String] = []
        var helper = ""
        var session = ""
        var users = ""
    }

    /// The History popover's reread of the folder's chats.
    private struct Reread: Step {
        var label: String { "History reread" }
        @MainActor func run(_ story: StoryContext) async throws { await story.app.workspace?.storyRefreshHistory() }
    }

    @MainActor private static func short(_ chat: Chat) -> String { String(chat.id.uuidString.prefix(8)).lowercased() }

    @MainActor private static func tab(_ story: StoryContext, _ short: String) -> Chat? {
        story.app.workspace?.tabs.compactMap(\.chat).first { Self.short($0) == short }
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kaar-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let archived = Archived()
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited; the CLIs' archives recorded") { story in
                let cast = AgentCast.of(story)
                cast.directory = directory
                let a = try story.activeChat()
                cast.chats["a"] = a
                AgentChannel.directory = directory
                AgentGrants.stopAll()
                Arsenal.shared.setAllowed(true)
                a.storySetMode(codex ? "fullAccess" : "default")
                Arsenal.shared.choose(.drive, a)
                StorylineSeams.setArchived = { provider, id, on in archived.calls.append("\(provider) \(id) \(on)") }
                story.atFinish { StorylineSeams.setArchived = nil }
            },
            SendTo("a", "hello"), TurnsDone("a", 1),
            // b: the user's own chat.
            CastChat("b"), SendTo("b", "plans"), TurnsDone("b", 1),
            Do("b's short id") { story in archived.users = Self.short(try AgentCast.of(story).chat("b")) },

            // A helper a opens, its work done.
            ArsenalTabGroups.MCP(what: "a helper", lines: { [ArsenalReach.call(2, "kore_new_chat", #"{"silent":true,"text":"part 1"}"#)] }) { replies, _ in
                archived.helper = ArsenalTabGroups.data(replies[2])["short"] as? String ?? ""
                return !archived.helper.isEmpty
            },
            Expect("the helper's answer in, its conversation kept", timeout: .seconds(30), found: { story in
                let helper = Self.tab(story, archived.helper)
                return "busy \(helper?.isBusy ?? true), session \(helper?.listedId ?? "none")"
            }) { story in
                guard let helper = Self.tab(story, archived.helper), !helper.isBusy, let session = helper.listedId else { return false }
                archived.session = session
                return helper.opener != nil
            },
            // The scripted CLI lists only forks: the helper's session, as the CLI's own list would have it.
            Do("the helper in History") { story in
                guard let helper = Self.tab(story, archived.helper) else { throw StoryFailure.modelMissing("the helper's tab") }
                ScriptedWorld.shared.list(archived.session, provider: provider, folder: helper.folder, title: "part 1")
            },
            Reread(),
            Do("a at Act limited") { story in Arsenal.shared.choose(.own, try AgentCast.of(story).chat("a")) },

            // The user's own chat: refused, still open.
            ArsenalTabGroups.MCP(what: "archive b, the user's: refused", lines: {
                [ArsenalReach.call(2, "kore_archive", #"{"chat":"\#(archived.users)"}"#)]
            }) { replies, story in
                let said = ArsenalReach.text(replies[2])
                // A's helper finished its message: that report may ride this answer as its note.
                return said.error && AgentTools.withoutReports(said.text) == Chat.archiveLimitedLine && Self.tab(story, archived.users) != nil
            },
            // Its own helper: archived.
            ArsenalTabGroups.MCP(what: "archive its helper", lines: { [ArsenalReach.call(2, "kore_archive", #"{"chat":"\#(archived.helper)"}"#)] }) { replies, _ in
                let said = ArsenalReach.text(replies[2])
                return !said.error && said.text.contains("Archived")
            },
            Expect("its tab gone, History's archive written", found: { _ in archived.calls.joined(separator: " | ") }) { story in
                Self.tab(story, archived.helper) == nil && archived.calls == ["\(provider) \(archived.session) true"]
            },
            Snapshot("helper-archived"),
            // Put back: in History, not opened.
            ArsenalTabGroups.MCP(what: "put the helper back", lines: { [ArsenalReach.call(2, "kore_unarchive", #"{"chat":"\#(archived.session.prefix(8))"}"#)] }) { replies, _ in
                let said = ArsenalReach.text(replies[2])
                guard !said.error, said.text.contains("is back in History") else { throw StoryFailure.expectation("kore_unarchive said: \(said.text)") }
                return true
            },
            Expect("back in History, no tab", found: { _ in archived.calls.joined(separator: " | ") }) { story in
                archived.calls.last == "\(provider) \(archived.session) false"
                    && story.app.workspace?.tabs.contains { $0.chat?.listedId == archived.session } == false
            },
        ]
    }
}
