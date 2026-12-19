import AppKit
import KoreCore
import KoreUI
import src

final class BigToolRows: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }

    static let svg = String(repeating: "<path d=\"M0 0L10 10L20 0\"/>", count: 40) + "\n"
    static let huge = String(repeating: svg, count: 2_000) + "svg written\n"

    static func session(_ story: Storyline) -> String { "\(Swift.type(of: story).storyName)-\(story.variant.provider ?? "claude")" }

    static func history(_ session: String) -> [ChatEvent] {
        (1...12).flatMap { n -> [ChatEvent] in
            let turn = "\(session)-turn-\(n)"
            return [
                .userMessage(text: "Draw part \(n)", attachments: [], id: "\(session)-message-\(n)"),
                .turnStarted(turn, origin: .user, at: Date()),
                .toolStarted(ToolCall(id: "\(turn)-call", name: "Run", detail: "python3 - <<'EOF'", input: "python3 - <<'EOF'\nprint(svg)\nEOF")),
                .toolFinished(id: "\(turn)-call", output: n % 3 == 0 ? huge : "part \(n) drawn", isError: false),
                .text("\(turn)-answer", .answer, "Part \(n) is drawn."),
                .turnFinished(turn, .completed, duration: nil),
            ]
        }
    }

    @MainActor static func shown(_ story: StoryContext) -> String? {
        guard let rows = story.app.chat?.rows else { return "no chat" }
        let biggest = rows.compactMap(\.result).map(\.utf8.count).max() ?? 0
        return "rows \(rows.count), last \(rows.last?.text ?? "-"), biggest output \(biggest)"
    }

    @MainActor static func whole(_ story: StoryContext) -> Bool {
        guard let rows = story.app.chat?.rows, rows.last?.text == "Part 12 is drawn." else { return false }
        let big = rows.compactMap(\.result).filter { $0.hasSuffix("svg written\n") }
        return !big.isEmpty && big.allSatisfy { $0.utf8.count <= TranscriptLog.streamedKept * 2 + 64 }
    }

    override func steps() -> [any Step] {
        let session = Self.session(self)
        let agent = SessionSummary.Agent(rawValue: variant.provider ?? "claude") ?? .claude
        let open = Do("open the chat from History") { story in
            guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the folder's workspace") }
            workspace.open(SessionSummary(id: session, agent: agent, title: "Super Reg Library", updated: .now))
        }
        return super.steps() + [
            Do("a past chat whose tool rows wrote megabytes of SVG") { _ in ScriptedWorld.shared.sessions[session] = Self.history(session) },
            open,
            Expect("its turns shown, each big output kept as a tail", found: Self.shown, Self.whole),
            WaitIdle(),
            Snapshot("1-big-rows"),
            WindowCommand(.closeWindow),
            OpenFolder(),
            open,
            Expect("the same after the window opens again", found: Self.shown, Self.whole),
            WaitIdle(),
            Snapshot("2-reopened"),
        ]
    }
}
