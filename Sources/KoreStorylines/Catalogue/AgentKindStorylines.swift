import AppKit
import KoreUI
import src

/// A sub-agent's kind on hover: its name on the live card, in turn 1's opened "Worked for" fold
/// and on its agent map row says "Fork · knows this chat" or "Fresh · starts from its brief". A
/// Claude agent's kind comes with its spawn; a Codex child's a moment after, once Kore has read
/// its thread (`agentKind`), and none shows before. Snapshots: `<cli>-card`, `-fold`, `-map`.
final class AgentKindHover: ChatStoryline {
    override class var tags: Set<Tag> { [.agents] }

    static let fork = "Audit the decoder", fresh = "Find every NSImage(data:)"

    override class var script: CLIScript {
        // Both ways a kind arrives, on either CLI's chat: with the spawn (Claude's) in turn 1,
        // after it (a Codex child's thread read) in turn 2. Each CLI's own words for it are the
        // translators' (AgentKindTests).
        func spawn(_ turn: Int, sayKind: Bool) -> [Beat] {
            [("fork", fork, AgentKind.fork, nil as String?), ("fresh", fresh, .fresh, "haiku")].flatMap { id, name, kind, model -> [Beat] in
                let info = AgentInfo(
                    id: "\(id)\(turn)", parent: .main, toolId: "\(id)\(turn)", name: name, type: nil, model: model,
                    prompt: "\(name).", background: false, kind: sayKind ? kind : nil)
                return [.event(.agentSpawned(info))] + (sayKind ? [] : [.event(.agentKind(id: "\(id)\(turn)", kind))])
            }
        }
        let helper = AgentID.sub("fresh1")
        let finish: [Beat] = ["fork1", "fresh1"].flatMap { id -> [Beat] in
            [
                .event(.agentProgress(id: id, AgentProgress(tokens: 18_200, tools: 2, duration: .seconds(41)))),
                .event(.agentFinished(id: id, .completed, result: "Two paths decode whole; both are fixed in the diff.")),
            ]
        }
        return CLIScript(turns: [
            [.startTurn] + spawn(1, sayKind: true)
                + [
                    .event(.toolStarted(ToolCall(id: "read1", name: "Read", detail: "ImageDecode.swift", readOnly: true), agent: helper)),
                    .event(.toolFinished(id: "read1", output: "…", isError: false, agent: helper)),
                ] + finish + [.stream(.answer, "Both decode paths are bounded now."), .finishTurn(.completed)],
            [.startTurn] + spawn(2, sayKind: false) + [.wait(.interrupt)],
        ])
    }

    override func steps() -> [any Step] {
        let cli = variant.provider ?? "claude"
        return super.steps() + [
            Send("Bound the decoders"), TurnFinished(1),
            Self.kinds("fork1", .fork, "fresh1", .fresh),
            // Pressing a card in the closed fold opens the fold, and the card with its work.
            WaitIdle(),
            Press(Locator.agentCard(name: Self.fresh).action(.toggle)),
            WaitForElement(.id(StoryID.Transcript.agent("fresh1").part(.name))),
            WaitIdle(),
            Scroll(.fold(turn: 1), to: .top),
            WaitIdle(),
            // The last card in the fold: its line falls on the answer under it.
            Self.hover(StoryID.Transcript.agent("fresh1").part(.name), "fresh1"),
            Snapshot("\(cli)-fold"),
            Do("The tip goes") { _ in KoreTip.shared.hide() },

            Send("Again, live"),
            WaitForEvent("turn 2's kinds") { if case .agentKind(let id, _) = $0 { id == "fresh2" } else { false } },
            Self.kinds("fork2", .fork, "fresh2", .fresh),
            Scroll(.fold(turn: 1), to: .bottom),
            WaitForElement(.id(StoryID.Transcript.agent("fork2").part(.name))),
            WaitIdle(),
            Self.hover(StoryID.Transcript.agent("fork2").part(.name), "fork2"),
            Snapshot("\(cli)-card"),
            Do("The tip goes") { _ in KoreTip.shared.hide() },

            Press(.id(StoryID.Titlebar.agents)),
            Expect("the agent map open") { try $0.activeChat().isAgentMapOpen },
            AgentMapStories.faded(),
            WaitForElement(.id(StoryID.AgentMap.row("fresh2"))),
            Self.hover(StoryID.AgentMap.row("fresh2"), "fresh2"),
            Snapshot("\(cli)-map"),
            Do("The tip goes") { _ in KoreTip.shared.hide() },
        ]
    }

    static func kinds(_ a: String, _ ka: AgentKind, _ b: String, _ kb: AgentKind) -> Expect {
        Expect("\(a) a \(ka), \(b) \(kb)") { story in
            let transcript = try story.activeChat().transcript
            return transcript.agent(a)?.kind == ka && transcript.agent(b)?.kind == kb
        }
    }

    /// The line its view shows on hover, from the agent's kind, as the pointer resting on the
    /// element (a little in from its start: a map row starts with its wires and mark) shows it.
    static func hover(_ id: StoryID, _ agent: String) -> any Step {
        Do("The pointer rests on \(id.raw)") { story in
            guard let line = try story.activeChat().transcript.agent(agent)?.kind?.hoverLine else {
                throw StoryFailure.modelMissing("\(agent)'s kind")
            }
            guard let element = StoryElement(id), let frame = element.frame, let window = element.window else {
                throw StoryFailure.modelMissing("\(id.raw) on screen")
            }
            let inset: CGFloat = id.raw.contains("agentmap") ? 70 : 40
            KoreTip.shared.storyShow(line, at: CGPoint(x: frame.minX + inset, y: frame.midY), in: window)
        }
    }
}
