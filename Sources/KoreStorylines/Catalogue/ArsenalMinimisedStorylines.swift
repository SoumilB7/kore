import AppKit
import KoreLink
import KoreUI
import src

/// A window minimised to the Dock keeps its chats in reach (the owner, 2026-12-06: "you should
/// be able to do anything even without the window"): with the folder's window minimised, `kore`
/// lists it (marked minimised) and its chats, stops one's turn, and sends it a message, which it
/// answers; the window brought back after.
final class ArsenalMinimisedWindow: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    static let reply = "Answered from a minimised window."
    static let long = (1...200).map { "Line \($0) of a reply long enough to stop." }.joined(separator: "\n\n")

    override class var script: CLIScript {
        CLIScript(turns: [[.startTurn, .stream(.answer, long, chunk: 20), .finishTurn(.completed)], CLIScript.reply(reply)])
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kam-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let a = KoreCaller.chat("a")
        return super.steps() + [
            Do("agent control on, a at Workspace") { story in
                let cast = AgentCast.of(story)
                cast.chats["a"] = try story.activeChat()
                cast.directory = directory
                AgentChannel.directory = directory
                AgentGrants.stopAll()
                AgentGrants.setEnabled(true)
                AgentGrants.set(.drive, chat: try story.activeChat().id.uuidString)
            },
            CastChat("b"),
            Pace(20),
            SendTo("b", "write the long one"),
            Expect("b working") { story in try AgentCast.of(story).chat("b").isRunning },
            Do("minimise the window") { story in story.window?.miniaturize(nil) },
            Expect("the window minimised", timeout: .seconds(5)) { story in story.window?.isMiniaturized == true },
            KoreAs.json(["ls"], a, "the window listed, minimised, b in it") { o, cast in
                let windows = o["windows"] as? [[String: Any]] ?? []
                let chats = (o["chats"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String }
                return try windows.contains { $0["minimised"] as? Bool == true && $0["folder"] as? String != nil } && chats.contains(cast.id("b"))
            },
            KoreAs(["stop", "{b}"], a, "b stopped", expect: ["Stopped."]),
            Expect("b's turn over") { story in try !AgentCast.of(story).chat("b").isRunning },
            KoreAs(["send", "{b}", "and once more"], a, "sent to b") { status, _, _ in status == 0 },
            TurnsDone("b", 2),
            Expect("b answered") { story in try AgentCast.of(story).chat("b").transcript.entries.contains { $0.text == Self.reply } },
            Do("bring the window back") { story in story.window?.deminiaturize(nil) },
            Expect("the window back", timeout: .seconds(5)) { story in story.window?.isMiniaturized == false },
        ]
    }
}
