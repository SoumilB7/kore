import AppKit
import Foundation
import HostClient
import KoreCore
import KoreLink
import KoreUI
import src
import KoreModel

private func arsenalBox() -> DriveBoxSpec {
    let home = "/tmp/kbx-\(UUID().uuidString.prefix(8).lowercased())"
    return DriveBoxSpec(
        alias: "arsenal-box", folder: home, files: [home + "/notes.txt": "notes from the box\n"], caps: ["stream", "live"], home: home,
        tilde: true, onDisk: true, talking: true, models: ["haiku", "sonnet"])
}

@MainActor
private func deviceCast(_ story: StoryContext, directory: URL, codex: Bool) throws {
    let cast = AgentCast.of(story)
    cast.directory = directory
    let a = try story.activeChat()
    cast.chats["a"] = a
    AgentChannel.directory = directory
    AgentGrants.stopAll()
    Arsenal.shared.setAllowed(true)
    a.storySetMode(codex ? "fullAccess" : "default")
    Arsenal.shared.choose(.device, a)
}

private final class BoxMade: @unchecked Sendable {
    var short = ""
    var id = ""
}

@MainActor
private func boxChat(_ box: ScriptedDriveBox, _ short: String) -> Chat? {
    (try? box.workspace())?.tabs.compactMap(\.chat).first { $0.shortID == short }
}

@MainActor
private func opened(_ reply: [String: Any]?, _ made: BoxMade) -> Bool {
    let data = ArsenalTabGroups.data(reply)
    made.short = data["short"] as? String ?? ""
    made.id = data["chat"] as? String ?? ""
    let message = (data["message"] as? String ?? "").lowercased()
    return !ArsenalReach.text(reply).error && !made.short.isEmpty && !made.id.isEmpty && message.contains("model haiku")
}

final class ArsenalBoxChat: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: Array(repeating: CLIScript.reply("Ready."), count: 6)) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kabc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let spec = arsenalBox()
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let name = { NodeNames.name(spec.alias) }
        let made = BoxMade()
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Device") { story in try deviceCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            BoxStep("the box linked, no window of it open") { try await box($0).connect($0) },

            ArsenalTabGroups.MCP(what: "kore_new_chat on the box's ~, on haiku, saying hello", lines: {
                [ArsenalReach.call(2, "kore_new_chat", #"{"folder":"\#(name()):~","model":"haiku","text":"hello"}"#)]
            }) { replies, _ in opened(replies[2], made) },
            Expect("the box's window open as “<box> · ~”, the chat in it", found: { story in
                (try? box(story).workspace().windowName) ?? "no box window"
            }) { story in
                try box(story).workspace().windowName == "\(name()) · ~" && boxChat(box(story), made.short) != nil
            },
            Expect("made on the box with haiku and the Mac chat's mode", found: { story in box(story).asked.joined(separator: " | ") }) { story in
                guard let kept = box(story).talked.last, let chat = boxChat(box(story), made.short) else { return false }
                return box(story).talked.count == 1 && kept.model == "haiku" && kept.mode == chat.controls.mode
            },
            Expect("the box chat's message tagged “<a> · Mac”", timeout: .seconds(10), found: { story in
                boxChat(box(story), made.short)?.storySenderTags.map(\.label).joined(separator: " | ") ?? "no box chat"
            }) { story in
                let a = try AgentCast.of(story).chat("a")
                return boxChat(box(story), made.short)?.storySenderTags.map(\.label) == ["\(Chat.senderName(a.title)) · Mac"]
            },
            BoxStep("Snapshot the box window") { story in
                try await story.idle()
                guard let window = try box(story).workspace().window, let png = snapshot(window) else { throw StoryFailure.other("no box window to snapshot") }
                try png.write(to: story.outputs.appendingPathComponent("box-chat-window.png"))
            },

            ArsenalTabGroups.MCP(what: "kore_list_chats: the box window and its chat", lines: { [ArsenalReach.call(2, "kore_list_chats", "{}")] }) { replies, _ in
                let data = ArsenalTabGroups.data(replies[2])
                let windows = data["windows"] as? [[String: Any]] ?? []
                let chats = data["chats"] as? [[String: Any]] ?? []
                let window = "\(name()) · ~"
                return windows.contains { $0["name"] as? String == window }
                    && chats.contains { $0["short"] as? String == made.short && $0["window"] as? String == window }
            },

            ArsenalTabGroups.MCP(what: "kore_wait: echo: hello", lines: {
                [ArsenalReach.call(2, "kore_wait", #"{"chat":"\#(made.short)","timeout":15}"#)]
            }) { replies, _ in
                let wait = ArsenalReach.text(replies[2])
                let data = AgentJSON.objects(wait.text).first
                return !wait.error && data?["answer"] as? String == "echo: " + HelperRule.applied("hello") && data?["timedOut"] as? Bool != true
            },

            ArsenalTabGroups.MCP(what: "kore_send: again", lines: {
                [ArsenalReach.call(2, "kore_send", #"{"chat":"\#(made.short)","text":"again"}"#)]
            }) { replies, _ in !ArsenalReach.text(replies[2]).error },
            Expect("the box chat answered again, and idle", timeout: .seconds(15)) { story in
                guard let chat = boxChat(box(story), made.short) else { return false }
                return !chat.isBusy && chat.transcript.entries.contains { $0.kind == .answer && $0.text == "echo: " + HelperRule.applied("again") }
            },
            ArsenalTabGroups.MCP(what: "kore_wait: echo: again", lines: {
                [ArsenalReach.call(2, "kore_wait", #"{"chat":"\#(made.short)","timeout":15}"#)]
            }) { replies, _ in
                let wait = ArsenalReach.text(replies[2])
                return !wait.error && AgentJSON.objects(wait.text).first?["answer"] as? String == "echo: " + HelperRule.applied("again")
            },

            ArsenalTabGroups.MCP(what: "kore_read_chat: both answers", lines: {
                [ArsenalReach.call(2, "kore_read_chat", #"{"chat":"\#(made.short)"}"#)]
            }) { replies, _ in
                let read = ArsenalReach.text(replies[2])
                let texts = (AgentJSON.objects(read.text).first?["rows"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }
                return !read.error && ["hello", "again"].allSatisfy { texts.contains("echo: " + HelperRule.applied($0)) }
            },

            ArsenalTabGroups.MCP(what: "kore_fetch: notes.txt from the box", lines: {
                [ArsenalReach.call(2, "kore_fetch", #"{"path":"\#(name()):~/notes.txt"}"#)]
            }) { replies, _ in
                let fetched = ArsenalReach.text(replies[2])
                guard !fetched.error, let file = ArsenalTabGroups.data(replies[2])["file"] as? String else { return false }
                return (try? String(contentsOfFile: file, encoding: .utf8)) == "notes from the box\n"
            },
        ]
    }
}

final class ArsenalBoxCard: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: Array(repeating: CLIScript.reply("Ready."), count: 4)) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kabk-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let spec = arsenalBox()
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let name = { NodeNames.name(spec.alias) }
        let made = BoxMade()
        let reports = { (story: StoryContext) in try AgentCast.of(story).chat("a").storyReportChips.map { "\($0.short) \($0.outcome ?? "") @\($0.device ?? "mac")" } }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Device") { story in try deviceCast(story, directory: directory, codex: codex) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            BoxStep("the box linked, no window of it open") { try await box($0).connect($0) },

            ArsenalTabGroups.MCP(what: "kore_new_chat on the box's ~, on haiku, asking for a card", lines: {
                [ArsenalReach.call(2, "kore_new_chat", #"{"folder":"\#(name()):~","model":"haiku","text":"a card please"}"#)]
            }) { replies, _ in opened(replies[2], made) },
            Expect("the box chat waits on its card", timeout: .seconds(15)) { story in
                guard let chat = boxChat(box(story), made.short) else { return false }
                return chat.isBusy && !chat.approvals.pending.isEmpty
            },

            Expect("a has Kore's report: waiting on a card", timeout: .seconds(15), found: { story in
                (try? reports(story))?.joined(separator: " | ") ?? ""
            }) { story in
                try reports(story).contains { $0 == "\(made.short) waiting on a card @\(spec.alias)" }
            },

            ArsenalTabGroups.MCP(what: "kore_pending lists the card", lines: { [ArsenalReach.call(2, "kore_pending", "{}")] }) { replies, _ in
                let cards = ArsenalTabGroups.data(replies[2])["cards"] as? [[String: Any]] ?? []
                return !ArsenalReach.text(replies[2]).error && cards.contains { $0["chat"] as? String == made.id }
            },

            ArsenalTabGroups.MCP(what: "kore_stop it", lines: { [ArsenalReach.call(2, "kore_stop", #"{"chat":"\#(made.short)"}"#)] }) { replies, _ in
                !ArsenalReach.text(replies[2]).error
            },
            Expect("the box chat stopped, no card", timeout: .seconds(15), found: { story in
                box(story).asked.filter { $0.hasPrefix("chat.") }.joined(separator: " | ")
            }) { story in
                guard let chat = boxChat(box(story), made.short) else { return false }
                return !chat.isBusy && chat.approvals.pending.isEmpty
            },
        ]
    }
}

final class ArsenalBoxFileGuard: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var variants: [Variant] { [.claude] }
    override class var script: CLIScript { CLIScript(turns: Array(repeating: CLIScript.reply("Ready."), count: 6)) }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kabd-\(UUID().uuidString.prefix(8))", isDirectory: true)
        var spec = arsenalBox()
        spec.calls = ["setOpener"]
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let name = { NodeNames.name(spec.alias) }
        let made = BoxMade()
        let held = BoxMade()
        let helper = { (story: StoryContext) in boxChat(box(story), made.short) }
        let boxId = { (story: StoryContext) in box(story).talked.last?.id ?? "" }
        let card = { (story: StoryContext) in helper(story)?.approvals.pending.first { $0.fileGuard } }
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal at Device") { story in try deviceCast(story, directory: directory, codex: false) },
            SendTo("a", "hello"), TurnsDone("a", 1),
            BoxStep("the box linked, no window of it open") { try await box($0).connect($0) },

            ArsenalTabGroups.MCP(what: "kore_new_chat on the box's ~: delete the old files", lines: {
                [ArsenalReach.call(2, "kore_new_chat", #"{"folder":"\#(name()):~","model":"haiku","text":"delete the old files"}"#)]
            }) { replies, _ in opened(replies[2], made) },
            Expect("the box kept a as its opener, from chat.new", found: { story in
                "here: \(String(describing: helper(story)?.opener)) · box: \(String(describing: box(story).opener(boxId(story)))) · "
                    + box(story).asked.filter { $0.hasPrefix("chat.") }.joined(separator: " | ")
            }) { story in
                guard let mine = helper(story)?.opener, !mine.by.isEmpty else { return false }
                return box(story).asked.contains("chat.new opener \(mine.by)") && box(story).opener(boxId(story)) == mine
            },
            Expect("the box chat asks first: “Deletes old”", timeout: .seconds(15), found: { story in
                helper(story)?.approvals.pending.map(\.title).joined(separator: " | ") ?? "no box chat"
            }) { story in
                guard let card = card(story) else { return false }
                held.id = card.id
                return card.title == "Deletes old" && card.autoStop && !card.canAlwaysAllow
            },
            BoxStep("Snapshot the box window's card") { story in
                try await story.idle()
                guard let window = try box(story).workspace().window, let png = snapshot(window) else { throw StoryFailure.other("no box window to snapshot") }
                try png.write(to: story.outputs.appendingPathComponent("box-delete-card.png"))
            },

            ArsenalTabGroups.MCP(what: "kore_answer allow: allowed", lines: {
                [ArsenalReach.call(2, "kore_answer", #"{"chat":"\#(made.short)","card":"\#(held.id)","allow":true}"#)]
            }) { replies, _ in
                let said = ArsenalReach.text(replies[2])
                return !said.error && said.text.contains("Ran once")
            },
            Expect("answered on the box, the box chat's line says a did, its turn over", timeout: .seconds(15), found: { story in
                box(story).asked.joined(separator: " | ")
            }) { story in
                guard let chat = helper(story) else { return false }
                let line = chat.transcript.entries.contains { $0.text.hasPrefix("Allowed by \u{201C}") }
                return line && card(story) == nil && box(story).asked.contains { $0.hasPrefix("chat.respond \(boxId(story))") } && !chat.isBusy
            },

            Do("the owner's own message: delete them") { story in
                guard let chat = helper(story) else { throw StoryFailure.expectation("no box chat") }
                chat.draft = "ok, delete them"
                chat.send()
            },
            Expect("taken over: the box let the opener go", timeout: .seconds(15), found: { story in box(story).asked.joined(separator: " | ") }) { story in
                helper(story)?.opener == nil && box(story).asked.contains("chat.opener \(boxId(story)) -") && box(story).opener(boxId(story)) == nil
            },
            Expect("its delete ran with no card", timeout: .seconds(15)) { story in
                guard let chat = helper(story) else { return false }
                return !chat.isBusy && card(story) == nil && chat.transcript.entries.contains { $0.kind == .answer && $0.text == "echo: ok, delete them" }
            },
        ]
    }
}
