import Foundation
import KoreCore
import KoreLink
import KoreUI
import src

// Messages from other chats (arsenal-messages.html, the owner via Kore-main, 2026-12-02): an
// orchestrator's ask is a message box with its sender's tag; a report is never a message while
// its parent works: it rides in on the parent's next Kore tool answer as a whisper on the
// timeline, or wakes an idle parent once, its reports one group. The record keeps both across
// a restart.

/// a's chat at a socket of this run's, Arsenal at Act unlimited, in a mode that opens chats of its CLI.
@MainActor
private func messagesCast(_ story: StoryContext, directory: URL, codex: Bool) throws {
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
private func short(_ chat: Chat) -> String { String(chat.id.uuidString.prefix(8)).lowercased() }

/// The open chat with that short id, in any window.
@MainActor
private func chat(_ story: StoryContext, _ id: String) -> Chat? {
    story.app.workspace?.tabs.compactMap(\.chat).first { short($0) == id }
}

/// A helper's one turn: it works until let go (`release`), then answers `last` and ends.
private func held(_ last: String) -> CLIScript {
    CLIScript(turns: [[.startTurn, .wait(.release)] + Beat.answer(last) + [.finishTurn(.completed)]])
}

/// Lets each named helper's scripted turn go on, all at once.
@MainActor
private func letGo(_ ids: [String], _ story: StoryContext) throws {
    for id in ids {
        guard let helper = chat(story, id), let backend = ScriptedWorld.shared.backend(session: helper.sessionId) else {
            throw StoryFailure.other("no scripted helper \(id)")
        }
        backend.release()
    }
}

/// kore_new_chat, silent, with `text`: the new chat's short id kept.
private func helper(_ made: ArsenalTabGroups.Made, _ text: String) -> ArsenalTabGroups.MCP {
    ArsenalTabGroups.MCP(what: "a helper: \(text)", lines: { [ArsenalReach.call(2, "kore_new_chat", #"{"silent":true,"text":"\#(text)"}"#)] }) { replies, _ in
        guard let id = ArsenalTabGroups.data(replies[2])["short"] as? String else { return false }
        made.ids.append(id)
        return true
    }
}

/// A step made when it runs: its element ids name chats and rows made before it.
private struct Later: Step {
    let label: String
    let make: @MainActor (StoryContext) throws -> any Step
    var timeout: Duration? { .seconds(20) }

    @MainActor func run(_ story: StoryContext) async throws { try await make(story).run(story) }
}

/// a's own messages, as its rows have them.
@MainActor
private func messages(_ chat: Chat) -> Int { chat.transcript.entries.count { $0.kind == .user } }

/// An orchestrator's ask (1d, 1e): the helper's box carries a's tag, the "From a:" lead hidden
/// there but sent whole; the helper's rail has it as a turn, ↑ recall doesn't. A click on the
/// tag shows a.
final class ArsenalSenderTag: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    // a's first turn, and the one its helper's report wakes.
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Noted.")]) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kast-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        final class Said: @unchecked Sendable { var name = ""; var text = "" }
        let said = Said()
        let b = { (story: StoryContext) throws -> Chat in
            guard let id = made.ids.first, let b = chat(story, id) else { throw StoryFailure.other("no helper") }
            return b
        }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            Do("a's ask, its name before it, as agents write") { story in
                said.name = Chat.senderName(try AgentCast.of(story).chat("a").title)
                said.text = "From \(said.name): Restore mybox now."
            },
            UseScript(CLIScript(turns: [CLIScript.reply("Restoring.")]), for: provider),
            ArsenalTabGroups.MCP(what: "a helper with a's ask", lines: {
                [ArsenalReach.call(2, "kore_new_chat", #"{"silent":true,"text":"\#(said.text)"}"#)]
            }) { replies, _ in
                guard let id = ArsenalTabGroups.data(replies[2])["short"] as? String else { return false }
                made.ids = [id]
                return true
            },
            Expect("the helper's box: a's tag, the lead hidden, the text sent whole, no notice row", timeout: .seconds(15), found: { story in
                (try? b(story).storySenderTags.map { "\($0.name) | \($0.shown) | \($0.text)" }.joined(separator: " / ")) ?? "no helper"
            }) { story in
                let helper = try b(story)
                let tags = helper.storySenderTags
                return tags.count == 1 && tags[0].name == said.name && tags[0].shown == "Restore mybox now." && tags[0].text == HelperRule.applied(said.text)
                    && !helper.transcript.entries.contains { $0.kind == .notice && $0.text.hasPrefix("Arsenal · sent by") }
            },
            Expect("a turn in the helper's rail; not one ↑ brings back", found: { story in
                (try? "rail \(b(story).storyRailCount), recall \(b(story).storySentMessages)") ?? ""
            }) { story in try b(story).storyRailCount == 1 && b(story).storySentMessages.isEmpty },
            Do("the helper's tab in front") { story in
                guard let w = story.app.workspace, w.arsenalShow(try b(story)) else { throw StoryFailure.other("couldn't show the helper") }
            },
            Later(label: "its tag shown") { story in
                guard let entry = try b(story).storySenderTags.first?.entry else { throw StoryFailure.other("no tag") }
                return ExpectElement(.id(StoryID.Transcript.sender(entry)))
            },
            Snapshot("helper-tag"),
            Later(label: "Press the tag") { story in
                guard let entry = try b(story).storySenderTags.first?.entry else { throw StoryFailure.other("no tag") }
                return Press(.id(StoryID.Transcript.sender(entry)))
            },
            Expect("a's tab in front") { story in try story.activeChat() === AgentCast.of(story).chat("a") },
        ]
    }
}

/// A busy parent (1a): its helper's report makes no message; a's next Kore tool answer carries it
/// (a field and a note), once; the whisper sits on a's running turn, where it came in.
final class ArsenalReportBusy: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [CLIScript.reply("Ready."), [.startTurn, .wait(.interrupt), .finishTurn(.interrupted)], CLIScript.reply("Noted.")])
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kars-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        let a = { (story: StoryContext) in try AgentCast.of(story).chat("a") }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            SendTo("a", "work"),
            Expect("a working", timeout: .seconds(10)) { story in try a(story).isBusy },
            UseScript(held("Timers are back on mybox and the restore check passed (3/3)."), for: provider),
            helper(made, "restore mybox"),
            Do("the helper's work ends") { story in try letGo(made.ids, story) },
            Expect("its report waits: no message in a, which still works", timeout: .seconds(15), found: { story in
                (try? "pending \(a(story).pendingReports.count), messages \(messages(a(story))), busy \(a(story).isBusy)") ?? ""
            }) { story in
                let a = try a(story)
                return a.pendingReports.count == 1 && messages(a) == 2 && a.isBusy
            },

            // a's next tool answer carries it; the one after doesn't.
            ArsenalTabGroups.MCP(what: "two kore_list_chats: the first carries the report", lines: {
                [ArsenalReach.call(2, "kore_list_chats", "{}"), ArsenalReach.call(3, "kore_list_chats", "{}")]
            }) { replies, _ in
                let first = ArsenalReach.text(replies[2]).text
                let second = ArsenalReach.text(replies[3]).text
                let id = made.ids.first ?? "?"
                return first.contains("Reports: \u{201C}") && first.contains("(\(id)) ended its turn · \u{201C}Timers are back on mybox")
                    && first.contains("kore_read_chat \(id)") && !second.contains("Reports:")
            },
            Expect("a's whisper, on its running turn after “work”; still no message", found: { story in
                (try? a(story).storyReportChips.map { "\($0.short) \($0.outcome ?? "") wake=\($0.wake) turn=\($0.turn ?? "-")" }.joined()) ?? ""
            }) { story in
                let a = try a(story)
                let entries = a.transcript.entries
                guard let chip = a.storyReportChips.first, a.storyReportChips.count == 1,
                    let work = entries.lastIndex(where: { $0.kind == .user && $0.text == "work" })
                else { return false }
                return !chip.wake && chip.short == made.ids.first && chip.place > work && chip.turn != nil
                    // In the running turn (no row of its own yet), not the one “Ready.” ended.
                    && chip.turn != entries.first(where: { $0.kind == .answer })?.turn && a.isBusy
                    && messages(a) == 2 && a.pendingReports.isEmpty
            },
            Later(label: "the whisper shown") { story in
                guard let chip = try a(story).storyReportChips.first else { throw StoryFailure.other("no whisper") }
                return ExpectElement(.id(chip.id))
            },
            Snapshot("busy-whisper"),
            Do("a stopped") { story in try a(story).stop() },
            Expect("a idle, never woken: nothing was left to say", timeout: .seconds(10)) { story in
                let a = try a(story)
                return !a.isBusy && messages(a) == 2
            },
            MinuteWait(seconds: 1),
            Expect("still no wake") { story in try messages(a(story)) == 2 },
        ]
    }
}

/// An idle parent (1b): two reports that come together wake it once, one group of whispers; no
/// new message box, header, rail tick or ↑ entry.
final class ArsenalReportWake: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Both are done.")]) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/karw-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        final class Before: @unchecked Sendable { var rail = 0; var recall: [String] = []; var headers: [UUID] = [] }
        let before = Before()
        let a = { (story: StoryContext) in try AgentCast.of(story).chat("a") }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            UseScript(held("Timers are back on mybox and the restore check passed (3/3)."), for: provider),
            helper(made, "restore mybox"),
            UseScript(held("DONE. The page is open."), for: provider),
            helper(made, "write the page"),
            Do("a's rail, ↑ and headers, before") { story in
                let a = try a(story)
                (before.rail, before.recall, before.headers) = (a.storyRailCount, a.storySentMessages, a.storyHeaders)
            },
            Do("both helpers' work ends at once") { story in try letGo(made.ids, story) },
            TurnsDone("a", 2),
            Expect("one wake: two whispers in one group, in the order they came", found: { story in
                (try? a(story).storyReportChips.map { "\($0.short) wake=\($0.wake)" }.joined(separator: ", ")) ?? ""
            }) { story in
                let chips = try a(story).storyReportChips
                return chips.count == 2 && chips.allSatisfy(\.wake) && Set(chips.map(\.entry)).count == 1 && Set(chips.map(\.short)) == Set(made.ids)
            },
            Expect("no new header, rail tick or ↑ entry", found: { story in
                (try? "rail \(a(story).storyRailCount), recall \(a(story).storySentMessages), headers \(a(story).storyHeaders.count)") ?? ""
            }) { story in
                let a = try a(story)
                return a.storyRailCount == before.rail && a.storySentMessages == before.recall && a.storyHeaders == before.headers
            },
            Later(label: "the group shown") { story in
                guard let chip = try a(story).storyReportChips.first else { throw StoryFailure.other("no whispers") }
                return ExpectElement(.id(StoryID.Transcript.reports(chip.entry)))
            },
            Snapshot("wake-group"),
        ]
    }
}

/// The outcomes' colours (1c): a helper waiting on a card is amber, one whose CLI ended red.
final class ArsenalReportColours: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Noted.")]) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/karc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        let card = Approval(id: "push", title: "Allow git push to origin/next-0.3.11?", detail: nil, body: "git push", canAlwaysAllow: false, questions: [])
        let a = { (story: StoryContext) in try AgentCast.of(story).chat("a") }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            UseScript(CLIScript(turns: [[.startTurn, .wait(.release), .approval(card, allow: [.finishTurn(.completed)], deny: [.finishTurn(.completed)])]]), for: provider),
            helper(made, "push it"),
            UseScript(CLIScript(turns: [[.startTurn, .wait(.release), .event(.exited(status: 1))]]), for: provider),
            helper(made, "check the docs"),
            Do("both helpers go on at once") { story in try letGo(made.ids, story) },
            TurnsDone("a", 2),
            Expect("an amber whisper for the card, a red one for the CLI that ended", found: { story in
                (try? a(story).storyReportChips.map { "\($0.outcome ?? "") \($0.tone)" }.joined(separator: ", ")) ?? ""
            }) { story in
                let chips = try a(story).storyReportChips
                return chips.count == 2
                    && chips.contains { $0.outcome == "waiting on a card" && $0.tone == "warning" && $0.short == made.ids.first }
                    && chips.contains { $0.outcome == "its CLI ended" && $0.tone == "danger" && $0.short == made.ids.last }
            },
            Later(label: "the whispers shown") { story in
                guard let chip = try a(story).storyReportChips.first else { throw StoryFailure.other("no whispers") }
                return ExpectElement(.id(StoryID.Transcript.reports(chip.entry)))
            },
            Snapshot("outcome-colours"),
        ]
    }
}

/// After a restart (the tab closed and reopened from its session): a's whisper given on a tool
/// answer and its wake are whispers still, in place; the helper's message keeps a's tag.
final class ArsenalTagsRestart: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [CLIScript.reply("Ready."), [.startTurn, .wait(.interrupt), .finishTurn(.interrupted)], CLIScript.reply("Noted.")])
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/katr-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        final class Kept: @unchecked Sendable { var chips: [String] = []; var tag = "" }
        let kept = Kept()
        let a = { (story: StoryContext) in try AgentCast.of(story).chat("a") }
        let shape = { (chat: Chat) in chat.storyReportChips.map { "\($0.short) \($0.outcome ?? "") wake=\($0.wake)" } }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            SendTo("a", "work"),
            Expect("a working", timeout: .seconds(10)) { story in try a(story).isBusy },
            UseScript(held("Timers are back on mybox."), for: provider),
            helper(made, "restore mybox"),
            Do("the first helper's work ends") { story in try letGo([made.ids[0]], story) },
            Expect("its report waits", timeout: .seconds(15)) { story in try a(story).pendingReports.count == 1 },
            ArsenalTabGroups.MCP(what: "kore_list_chats carries it", lines: { [ArsenalReach.call(2, "kore_list_chats", "{}")] }) { replies, _ in
                ArsenalReach.text(replies[2]).text.contains("Reports: ")
            },
            UseScript(held("DONE. The page is open."), for: provider),
            helper(made, "write the page"),
            Do("a stopped") { story in try a(story).stop() },
            Expect("a idle", timeout: .seconds(10)) { story in try !a(story).isBusy },
            Do("the second helper's work ends") { story in try letGo([made.ids[1]], story) },
            TurnsDone("a", 3),
            Expect("a whisper from a tool answer, and a wake's", found: { story in (try? shape(a(story)).joined(separator: ", ")) ?? "" }) { story in
                let chips = try a(story).storyReportChips
                guard chips.count == 2, chips.contains(where: { !$0.wake }), chips.contains(where: \.wake) else { return false }
                kept.chips = shape(try a(story))
                return true
            },
            Expect("the first helper's message tagged with a's name", found: { story in
                chat(story, made.ids[0])?.storySenderTags.map(\.name).joined() ?? "no helper"
            }) { story in
                guard let tag = chat(story, made.ids[0])?.storySenderTags.first?.name, !tag.isEmpty else { return false }
                kept.tag = tag
                return true
            },

            // a closed and reopened: its whispers back as whispers, in their places.
            Command(.closeTab),
            Command(.reopenClosedTab),
            Expect("a reopened: the same whispers", timeout: .seconds(15), found: { story in (try? shape(story.activeChat()).joined(separator: ", ")) ?? "" }) { story in
                let reopened = try story.activeChat()
                return reopened !== (try a(story)) && shape(reopened) == kept.chips
                    && !reopened.transcript.entries.contains { $0.kind == .user && $0.sentBy == .kore && !$0.isReportRow }
            },
            Snapshot("reopened-whispers"),

            // The helper closed and reopened: its tag back.
            Do("the first helper's tab in front") { story in
                guard let w = story.app.workspace, let helper = chat(story, made.ids[0]), w.arsenalShow(helper) else { throw StoryFailure.other("couldn't show the helper") }
            },
            Command(.closeTab),
            Command(.reopenClosedTab),
            Expect("the helper reopened: a's tag on its message", timeout: .seconds(15), found: { story in
                (try? story.activeChat().storySenderTags.map(\.name).joined()) ?? ""
            }) { story in try story.activeChat().storySenderTags.map(\.name) == [kept.tag] },
            Snapshot("reopened-tag"),
        ]
    }
}

/// A helper that ends its turn with work still running in the background (the owner via
/// Kore-main, 2026-12-02): no whisper then; its background shell ends, its CLI starts a turn for
/// it, and that turn's end is the one report.
final class ArsenalReportBackground: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Noted.")]) }

    /// The helper's turn: a background shell started, "waiting", the turn ends; let go, the shell
    /// ends and the CLI's own turn for it says the result.
    private static let helperScript = CLIScript(turns: [
        [.startTurn, .event(.commandStarted(ActiveCommand(id: "stories", kind: .shell, title: "storylines", startedAt: .now, owner: .main)))]
            + Beat.answer("Storylines queued, waiting.") + [.finishTurn(.completed), .wait(.release),
            .event(.commandEnded(id: "stories", .completed, at: .now)), .startTurn]
            + Beat.answer("Storylines passed 30/30.") + [.finishTurn(.completed)],
    ])

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/karb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        let a = { (story: StoryContext) in try AgentCast.of(story).chat("a") }
        let b = { (story: StoryContext) throws -> Chat in
            guard let id = made.ids.first, let b = chat(story, id) else { throw StoryFailure.other("no helper") }
            return b
        }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            UseScript(Self.helperScript, for: provider),
            helper(made, "run the storylines"),
            Expect("the helper's turn ended, its shell still running", timeout: .seconds(15), found: { story in
                (try? "busy \(b(story).isBusy), background \(b(story).arsenalBackgroundBusy), held \(b(story).arsenalReportHeld)") ?? "no helper"
            }) { story in
                let b = try b(story)
                return !b.isBusy && b.arsenalBackgroundBusy && b.arsenalReportHeld
            },
            MinuteWait(seconds: 2),
            Expect("no whisper in a, nothing waiting for it") { story in
                let a = try a(story)
                return a.storyReportChips.isEmpty && a.pendingReports.isEmpty && messages(a) == 1
            },
            Snapshot("background-held"),
            Do("the helper's shell ends") { story in try letGo(made.ids, story) },
            TurnsDone("a", 2),
            Expect("one whisper: the woken turn's end, with its last line", found: { story in
                (try? a(story).storyReportChips.map { "\($0.short) \($0.outcome ?? "")" }.joined(separator: ", ")) ?? ""
            }) { story in
                let chips = try a(story).storyReportChips
                return try chips.count == 1 && chips[0].short == made.ids.first && chips[0].outcome == "ended its turn"
                    && a(story).transcript.entries.contains { $0.sender?.chips.contains { $0.last == "Storylines passed 30/30." } == true }
            },
            MinuteWait(seconds: 4),
            Expect("still one: no second report after the grace") { story in try a(story).storyReportChips.count == 1 },
            Snapshot("background-reported"),
        ]
    }
}

/// A helper that stops on a card (the owner via Kore-main, 0.3.12): a hears "waiting on a card"
/// once; the owner allows it, the helper finishes, and a hears that end too, with its last line.
final class ArsenalReportAfterCard: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    // a's first turn, and one for each report's wake.
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Noted."), CLIScript.reply("Noted.")]) }

    private static let card = Approval(id: "push", title: "Allow git push to origin/next-0.3.12?", detail: nil, body: "git push", canAlwaysAllow: false, questions: [])

    /// The helper's turn: the card; allowed, it pushes and ends.
    private static let helperScript = CLIScript(turns: [
        [.startTurn, .approval(card, allow: Beat.answer("Pushed to origin/next-0.3.12.") + [.finishTurn(.completed)], deny: [.finishTurn(.interrupted)])],
    ])

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/karac-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        let a = { (story: StoryContext) in try AgentCast.of(story).chat("a") }
        let b = { (story: StoryContext) throws -> Chat in
            guard let id = made.ids.first, let b = chat(story, id) else { throw StoryFailure.other("no helper") }
            return b
        }
        let said = { (story: StoryContext) in (try? a(story).storyReportChips.map { "\($0.outcome ?? "")" }) ?? [] }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            UseScript(Self.helperScript, for: provider),
            helper(made, "push it"),
            Expect("the helper waits on its card; a told once", timeout: .seconds(15), found: { story in said(story).joined(separator: ", ") }) { story in
                try !b(story).approvals.pending.isEmpty && said(story) == ["waiting on a card"]
            },
            TurnsDone("a", 2),
            MinuteWait(seconds: 1),
            Expect("still once") { story in said(story) == ["waiting on a card"] },
            Snapshot("card-told"),
            Do("the owner allows the card") { story in
                let helper = try b(story)
                guard let card = helper.approvals.pending.first else { throw StoryFailure.other("no card") }
                helper.answer(card, .allow)
            },
            TurnsDone("a", 3),
            Expect("the end told too, with its last line", found: { story in said(story).joined(separator: ", ") }) { story in
                let a = try a(story)
                return said(story) == ["waiting on a card", "ended its turn"]
                    && a.transcript.entries.contains { $0.sender?.chips.contains { $0.last == "Pushed to origin/next-0.3.12." } == true }
            },
            Snapshot("card-then-end"),
        ]
    }
}

/// Kore's queue (the owner, 2026-12-03): ⌘↩ while the chat works holds the message, shown queued;
/// the tab closed mid-turn and reopened, the chat sends it as an ordinary message once it's idle.
final class QueueKeyAcrossClose: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready."), [.startTurn, .wait(.interrupt), .finishTurn(.interrupted)]]) }

    override func steps() -> [any Step] {
        let provider = variant == .codex ? "codex" : "claude"
        let field = Locator.id(StoryID.Composer.field)
        let text = "Then update the docs"
        final class Kept: @unchecked Sendable { var first: Chat? }
        let kept = Kept()
        let shape = { (chat: Chat) in
            "held \(chat.heldSends.map(\.text)) rows \(chat.transcript.log.queued.map(\.entry.text)) busy \(chat.isBusy) draft “\(chat.draft)”"
        }
        return super.steps() + [
            Send("Write a sentence"), TurnFinished(1),
            Send("Run the long job"),
            Expect("its turn running", timeout: .seconds(10)) { try $0.activeChat().isBusy },
            WaitForFocus(field),
            TypeText(text),
            Key(KeyChord(.returnKey, .command)),
            Expect("held by Kore, shown queued, the composer empty", found: { story in (try? shape(story.activeChat())) ?? "" }) { story in
                let chat = try story.activeChat()
                kept.first = chat
                return chat.heldSends.map(\.text) == [text] && chat.transcript.log.queued.map(\.entry.text) == [text] && chat.draft.isEmpty && chat.isBusy
            },
            Later(label: "its queued row") { story in
                guard let row = try story.activeChat().transcript.log.queued.first else { throw StoryFailure.other("no queued row") }
                return ExpectElement(.id(StoryID.Composer.queued(row.entry.id)))
            },
            Snapshot("queued"),
            // Another tab keeps the window open; the chat's tab closes mid-turn.
            Command(.newTab),
            Command(.previousTab),
            Expect("the chat's tab in front") { story in try story.activeChat() === kept.first },
            Command(.closeTab),
            // Its turn runs: the tab asks "Stop turn?" first; Stop closes it.
            Later(label: "the close question's Stop") { story in
                guard let tab = story.app.workspace?.activeTab else { throw StoryFailure.modelMissing("the tab") }
                return Press(.id(StoryID.Tabs.tab(tab.id).part(.allow)))
            },
            Expect("the chat's tab closed", timeout: .seconds(10)) { story in
                story.app.workspace?.tabs.contains { $0.chat === kept.first } == false
            },
            UseScript(CLIScript(turns: [CLIScript.reply("Docs updated.")]), for: provider),
            Command(.reopenClosedTab),
            Expect("reopened: it went as an ordinary message and was answered", timeout: .seconds(15), found: { story in
                (try? story.activeChat()).map { shape($0) + " answer “\($0.transcript.entries.last { $0.kind == .answer }?.text ?? "")”" } ?? ""
            }) { story in
                let chat = try story.activeChat()
                return chat !== kept.first && chat.heldCount == 0 && chat.transcript.log.queued.isEmpty && !chat.isBusy && chat.draft.isEmpty
                    && chat.transcript.entries.contains { $0.kind == .user && $0.text == text }
                    && chat.transcript.entries.last { $0.kind == .answer }?.text == "Docs updated."
            },
            Snapshot("sent-after-reopen"),
        ]
    }
}

/// A chat's two ways to send another (the owner, 2026-12-03): `kore_send` queues by default,
/// Kore holding it until the helper's work ends; `when: now` goes into its running turn at once.
/// The note goes first, as its CLI takes it; the queued job after the work has ended.
final class ArsenalSendQueueOrNow: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript {
        CLIScript(turns: [CLIScript.reply("Ready."), CLIScript.reply("Noted."), CLIScript.reply("Noted."), CLIScript.reply("Noted.")])
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kasq-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let made = ArsenalTabGroups.Made()
        let b = { (story: StoryContext) throws -> Chat in
            guard let id = made.ids.first, let b = chat(story, id) else { throw StoryFailure.other("no helper") }
            return b
        }
        let sent = { (chat: Chat) in chat.transcript.entries.filter { $0.kind == .user }.map { String($0.text.suffix(12)) } }
        let send = { (id: Int, text: String, when: String?) in
            ArsenalReach.call(id, "kore_send", #"{"chat":"\#(made.ids.first ?? "")","text":"\#(text)"\#(when.map { #","when":"\#($0)""# } ?? "")}"#)
        }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Act unlimited") { story in try messagesCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            UseScript(
                CLIScript(turns: [
                    [.startTurn, .wait(.release)] + Beat.answer("First job done.") + [.finishTurn(.completed)],
                    CLIScript.reply("Noted the note."), CLIScript.reply("Queued job done."),
                ]), for: provider),
            helper(made, "first job"),
            Expect("the helper working", timeout: .seconds(15)) { story in try b(story).isBusy },
            ArsenalTabGroups.MCP(what: "kore_send, queued by default", lines: { [send(2, "queued job", nil)] }) { replies, _ in
                ArsenalTabGroups.data(replies[2])["message"] as? String == Chat.heldLine
            },
            Expect("Kore holds it, its CLI hasn't it", found: { story in (try? "\(b(story).heldSends.map(\.text)) sent \(sent(b(story)))") ?? "" }) { story in
                try b(story).heldSends.map(\.text).last?.hasSuffix("queued job") == true && !sent(b(story)).contains { $0.hasSuffix("queued job") }
            },
            ArsenalTabGroups.MCP(what: "kore_send now", lines: { [send(3, "quick note", "now")] }) { replies, _ in
                (ArsenalTabGroups.data(replies[3])["message"] as? String)?.hasPrefix("Sent into its running turn") == true
            },
            Expect("two queued rows, each with a's tag", timeout: .seconds(10), found: { story in
                (try? b(story).transcript.log.queued.map { "\($0.entry.text.suffix(12)) · \($0.entry.sender?.name ?? "-")" }.joined(separator: ", ")) ?? ""
            }) { story in
                let rows = try b(story).transcript.log.queued
                return rows.count == 2 && rows.allSatisfy { $0.entry.sender?.name == Chat.senderName(try! AgentCast.of(story).chat("a").title) }
            },
            Do("the helper's tab in front") { story in
                guard let w = story.app.workspace, w.arsenalShow(try b(story)) else { throw StoryFailure.other("couldn't show the helper") }
            },
            Snapshot("queue-and-now"),
            Do("the helper's first job ends") { story in try letGo([made.ids[0]], story) },
            Expect("the note first, as its CLI took it; the queued job once the work ended", timeout: .seconds(20), found: { story in
                (try? "\(sent(b(story))) held \(b(story).heldCount)") ?? ""
            }) { story in
                let helper = try b(story)
                let order = sent(helper).suffix(2)
                return order.count == 2 && order.first?.hasSuffix("quick note") == true && order.last?.hasSuffix("queued job") == true
                    && helper.heldCount == 0 && !helper.isBusy && helper.transcript.entries.last { $0.kind == .answer }?.text == "Queued job done."
            },
            Snapshot("queue-sent"),
        ]
    }
}
