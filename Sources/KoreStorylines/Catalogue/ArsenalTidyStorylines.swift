import Foundation
import KoreCore
import KoreLink
import KoreUI
import src
import KoreModel

@MainActor
func usersGroup(_ story: StoryContext) throws -> UUID {
    guard let w = story.app.workspace else { throw StoryFailure.other("no window") }
    let provider = try story.activeChat().provider.id
    let chats = (0..<2).compactMap { _ in w.start(provider: provider, model: nil, select: false) }
    let tabs = w.tabs.filter { tab in chats.contains { $0 === tab.chat } }
    guard tabs.count == 2, let group = w.newGroup(with: tabs) else { throw StoryFailure.other("no group") }
    w.rename(group: group, to: "Mine")
    return group
}

@MainActor
private func arsenalCast(_ story: StoryContext, directory: URL, codex: Bool) throws {
    let cast = AgentCast.of(story)
    cast.directory = directory
    let a = try story.activeChat()
    cast.chats["a"] = a
    AgentChannel.directory = directory
    AgentGrants.stopAll()
    Arsenal.shared.setAllowed(true)
    a.storySetMode(codex ? "fullAccess" : "default")
    Arsenal.shared.choose(.drive, a)
}

@MainActor
private func short(_ chat: Chat) -> String { chat.shortID }

@MainActor
private func chat(_ story: StoryContext, _ id: String) -> Chat? {
    story.app.workspace?.tabs.compactMap(\.chat).first { short($0) == id }
}

@MainActor
private func doneNotes(_ story: StoryContext) throws -> Int {
    try AgentCast.of(story).chat("a").storyReportChips.count
}

final class ArsenalTabsTidy: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/katt-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let made = ArsenalTabGroups.Made()
        final class Users: @unchecked Sendable { var group: UUID?; var line = "" }
        let users = Users()
        let mine = { (story: StoryContext) -> String in
            guard let w = story.app.workspace, let id = users.group, let group = w.tabGroups.group(id) else { return "gone" }
            return "\(group.name) \(group.madeBy ?? "user") \(group.folded) " + w.members(of: id).compactMap { $0.chat.map(short) }.joined(separator: " ")
        }
        let strip = { (story: StoryContext) -> String in story.app.workspace?.arsenalOrderLine().replacingOccurrences(of: "*", with: "") ?? "" }
        let task = "Fix the tests"
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Workspace") { story in try arsenalCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            Do("the user's own group, Mine, of two tabs") { story in
                users.group = try usersGroup(story)
                users.line = mine(story)
            },

            ArsenalTabGroups.MCP(what: "three helpers for one task", lines: {
                (2...4).map { ArsenalReach.call($0, "kore_new_chat", #"{"silent":true,"group":"\#(task)","text":"part \#($0 - 1)"}"#) }
            }) { replies, _ in
                let answers = (2...4).map { ArsenalTabGroups.data(replies[$0]) }
                made.ids = answers.compactMap { $0["short"] as? String }
                return made.ids.count == 3 && answers.allSatisfy { ($0["message"] as? String)?.contains("In group “\(task)”.") == true }
            },
            Expect("grouped beside a, the user's group after, as it was", found: { story in strip(story) + " | " + mine(story) }) { story in
                let a = try AgentCast.of(story).chat("a")
                let line = strip(story)
                let first = "\(short(a)) [\(task): \(made.ids.joined(separator: " "))] [Mine:"
                return line.contains(first) && mine(story) == users.line
            },
            Snapshot("helpers-beside-it"),
            ArsenalTabGroups.MCP(what: "kore_list_chats: opened by a, mine", lines: { [ArsenalReach.call(2, "kore_list_chats", "{}")] }) { replies, story in
                let a = try AgentCast.of(story).chat("a")
                let rows = ArsenalTabGroups.data(replies[2])["chats"] as? [[String: Any]] ?? []
                let helpers = rows.filter { made.ids.contains($0["short"] as? String ?? "") }
                return helpers.count == 3 && helpers.allSatisfy { $0["openedBy"] as? String == short(a) && $0["mine"] as? Bool == true }
                    && !rows.contains { $0["mine"] != nil && !made.ids.contains($0["short"] as? String ?? "") }
            },

            Expect("three done notes in a", timeout: .seconds(30), found: { story in "\((try? doneNotes(story)) ?? -1)" }) { story in try doneNotes(story) == 3 },
            role("helpers idle") { story in made.ids.allSatisfy { chat(story, $0)?.isBusy == false } },

            ArsenalTabGroups.MCP(what: "close the three", lines: {
                made.ids.enumerated().map { ArsenalReach.call($0.offset + 2, "kore_close", #"{"chat":"\#($0.element)"}"#) }
            }) { replies, _ in (2...4).allSatisfy { !ArsenalReach.text(replies[$0]).error } },
            Expect("only a and the user's group, as it was", found: { story in strip(story) + " | " + mine(story) }) { story in
                let a = try AgentCast.of(story).chat("a")
                return strip(story).hasSuffix(": \(short(a)) [Mine: \(users.line.split(separator: " ").suffix(2).joined(separator: " "))]")
                    && mine(story) == users.line
            },
        ]
    }

    private func role(_ what: String, _ check: @escaping @MainActor (StoryContext) throws -> Bool) -> Expect {
        Expect(what, timeout: .seconds(20), check)
    }
}

final class ArsenalRollbackHelpers: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [
            CLIScript.reply("One."), CLIScript.reply("Two."),
            [.startTurn, .tool(name: "Bash", detail: "git commit -m wip", output: "[main 1a2b3c4] wip")] + Beat.answer("Three.") + [.finishTurn(.completed)],
            CLIScript.reply("OK."),
        ])
    }

    private static func helper(hold: Bool) -> CLIScript {
        CLIScript(turns: [hold ? [.startTurn, .wait(.interrupt), .finishTurn(.interrupted)] : CLIScript.reply("Done.")])
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/karh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        let notices = { (story: StoryContext) in try AgentCast.of(story).chat("a").transcript.entries.filter { $0.kind == .notice }.map(\.text) }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Workspace") { story in try arsenalCast(story, directory: directory, codex: codex) },
            SendTo("a", "one"), TurnsDone("a", 1),
            ArsenalTabGroups.MCP(what: "b, a chat a messages later", lines: { [ArsenalReach.call(2, "kore_new_chat", #"{"silent":true}"#)] }) { replies, _ in
                made.ids = [ArsenalTabGroups.data(replies[2])["short"] as? String ?? "?"]
                return made.ids[0] != "?"
            },
            SendTo("a", "two"), TurnsDone("a", 2),
            SendTo("a", "three"), TurnsDone("a", 3),

            UseScript(Self.helper(hold: false), for: provider),
            ArsenalTabGroups.MCP(what: "a message to b", lines: { [ArsenalReach.call(2, "kore_send", #"{"chat":"\#(made.ids[0])","text":"note this"}"#)] }) { replies, _ in
                !ArsenalReach.text(replies[2]).error
            },
            UseScript(Self.helper(hold: true), for: provider),
            ArsenalTabGroups.MCP(what: "a helper that keeps working", lines: { [ArsenalReach.call(2, "kore_new_chat", #"{"silent":true,"text":"long job"}"#)] }) { replies, _ in
                made.ids.append(ArsenalTabGroups.data(replies[2])["short"] as? String ?? "?")
                return made.ids[1] != "?"
            },
            UseScript(Self.helper(hold: false), for: provider),
            ArsenalTabGroups.MCP(what: "a helper that ends at once", lines: { [ArsenalReach.call(2, "kore_new_chat", #"{"silent":true,"text":"quick job"}"#)] }) { replies, _ in
                made.ids.append(ArsenalTabGroups.data(replies[2])["short"] as? String ?? "?")
                return made.ids[2] != "?"
            },
            Expect("the long one working, the quick one's and b's done notes in a", timeout: .seconds(30), found: { story in
                "busy \(chat(story, made.ids[1])?.isBusy == true), notes \((try? doneNotes(story)) ?? -1)"
            }) { story in try chat(story, made.ids[1])?.isBusy == true && chat(story, made.ids[2])?.isBusy == false && doneNotes(story) == 2 },
            Expect("a idle") { story in try !AgentCast.of(story).chat("a").isBusy },

            Do("a rolled back to before “three”") { story in
                let a = try AgentCast.of(story).chat("a")
                guard let three = a.transcript.entries.first(where: { $0.kind == .user && $0.text == "three" }) else { throw StoryFailure.other("no “three”") }
                a.rollBack(three)
            },
            Expect("rolled back; what stays done said", timeout: .seconds(10), found: { story in (try? notices(story))?.joined(separator: " | ") ?? "" }) { story in
                let said = try notices(story)
                return said.contains("Rolled back. Files not changed.") && said.contains("Still done: 1 commit, 1 message to another chat")
            },
            Expect("the helpers no longer a's: no reports, no opener") { story in
                made.ids.dropFirst().allSatisfy { chat(story, $0)?.arsenalReportTo == nil && chat(story, $0)?.opener == nil }
            },
            Expect("offered: the one still working") { story in
                try AgentCast.of(story).chat("a").rollbackOrphansLine == "1 chat it opened is still working"
            },
            ExpectElement(.id(StoryID.Composer.rollbackStop)),
            Snapshot("rollback-stop-them"),
            Press(.id(StoryID.Composer.rollbackStop)),
            Expect("the long one stopped, the offer gone", timeout: .seconds(10)) { story in
                try chat(story, made.ids[1])?.isBusy == false && AgentCast.of(story).chat("a").rollbackOrphansLine == nil
            },
            ExpectElement(.id(StoryID.Composer.rollbackStop), .absent),
            MinuteWait(seconds: 2),
            Expect("no done note in a since", found: { story in "\((try? doneNotes(story)) ?? -1)" }) { story in try doneNotes(story) == 0 },
        ]
    }
}
