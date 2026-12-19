import AppKit
import KoreModel
import KoreUI
import src

final class NeedsYouCue: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .approvals, .gate] }

    static let run = Approval(id: "ny-run", title: "Run ls -la", detail: "List the folder", body: "ls -la", canAlwaysAllow: false, questions: [])
    static let question = Approval(
        id: "ny-ask", title: "", detail: nil, body: nil, canAlwaysAllow: false,
        questions: [Approval.Question(id: "Which folder?", text: "Which folder?", options: [.init(label: "Sources", description: "The code")])])
    static let helper = "ny-helper"
    static let helperRun = Approval(
        id: "ny-sub", title: "Run swift build", detail: "Build", body: "swift build", canAlwaysAllow: false, questions: [], agent: .sub(helper))

    override class var script: CLIScript {
        CLIScript(turns: [
            [.startTurn, .approval(run, allow: Beat.answer("Listed."), deny: []), .finishTurn(.completed)],
            [.startTurn, .approval(question, allow: Beat.answer("Got it."), deny: Beat.answer("Skipped.")), .finishTurn(.completed)],
            [
                .startTurn,
                .event(.agentSpawned(AgentInfo(id: helper, parent: .main, toolId: nil, name: "Check the build", type: nil, model: nil, prompt: "Build it", background: false))),
                .approval(helperRun, allow: [.event(.agentFinished(id: helper, .completed, result: "Built")), .stream(.answer, "The helper built it.")], deny: []),
                .finishTurn(.completed),
            ],
            [.startTurn, .stream(.answer, "1. List the folder.\n2. Build."), .event(.planReady), .finishTurn(.completed)],
        ])
    }

    @MainActor static func mark(_ story: StoryContext, helper: Bool = false) -> StoryID? {
        guard let tabs = story.app.workspace?.tabs, let chat = tabs.first?.chat else { return nil }
        let same = tabs.filter { $0.chat === chat }
        guard let tab = helper ? same.dropFirst().first : same.first else { return nil }
        return StoryID.Tabs.tab(tab.id).part(.needsYou)
    }

    @MainActor static func shows(_ id: StoryID?) -> Bool { id.flatMap { StoryElement($0) } != nil }

    @MainActor static func ask(_ story: StoryContext) throws -> CardAsk? { try story.activeChat().approvals.ask }

    @MainActor static func board(_ story: StoryContext) -> ChatTab? { story.app.workspace?.tabs.first { $0.board != nil } }

    @MainActor static func waiting(_ story: StoryContext) throws -> Chat {
        let shown = story.app.workspace?.tabs.flatMap { [$0.chat].compactMap { $0 } + ($0.board?.orderedChats ?? []) } ?? []
        guard let chat = shown.first(where: { $0.approvals.ask == .planReady }) else { throw StoryFailure.modelMissing("the waiting chat") }
        return chat
    }

    override func steps() -> [any Step] {
        super.steps() + [
            Send("List the folder"),
            WaitForElement(.id(StoryID.Approval.card(Self.run.id).part(.allow))),
            Expect("the tab still turning, with the point: it asks to go ahead") { story in
                try Self.ask(story) == .permission && Self.shows(Self.mark(story)) && StoryElement(StoryID.Tabs.tab(try TabGroupProbe.tab(story, 0).id).part(.working)) != nil
            },
            Snapshot("1-asks-to-go-ahead"),
            Do("the chat at Arsenal Full, its spinner the point's amber") { story in try story.activeChat().arsenal = .full },
            PointRingedOff(),
            Snapshot("2-full-tier"),
            Do("back to no tier") { story in try story.activeChat().arsenal = nil },
            Do("History lists this chat") { story in
                let chat = try story.activeChat()
                guard let session = chat.listedId else { throw StoryFailure.modelMissing("the chat's session") }
                ScriptedWorld.shared.list(session, provider: chat.provider.id, folder: chat.folder, title: "List the folder")
            },
            Press(.id(StoryID.Titlebar.history)),
            Expect("its History row shows the point") { story in
                guard let session = try story.activeChat().listedId else { return false }
                return Self.shows(StoryID.History.row(session).part(.needsYou))
            },
            Snapshot("3-history"),
            StartChat(),
            Do("group the waiting chat and fold it") { story in
                let workspace = try TabGroupProbe.workspace(story)
                let id = workspace.newGroup(with: try TabGroupProbe.tab(story, 0))
                workspace.toggleFold(id)
            },
            Expect("the folded chip lit, the waiting point after its count") { story in
                Self.shows(StoryID.TabGroups.chip(try TabGroupProbe.group(story).id).part(.lit))
            },
            Snapshot("4-folded-group"),
            Do("unfold it") { story in try TabGroupProbe.workspace(story).toggleFold(try TabGroupProbe.group(story).id) },
            Press(.tab(1)),
            Press(.id(StoryID.Approval.card(Self.run.id).part(.allow))),
            TurnFinished(1),
            HistoryShown(),
            Expect("answered: the point gone from the tab and its shown History row") { story in
                guard let session = try story.activeChat().listedId, Self.shows(StoryID.History.row(session)) else { return false }
                return try Self.ask(story) == nil && !Self.shows(Self.mark(story)) && !Self.shows(StoryID.History.row(session).part(.needsYou))
            },
            Send("Ask me which folder"),
            WaitForElement(.id(StoryID.Approval.card(Self.question.id).part(.deny))),
            Expect("the point: it has a question") { story in try Self.ask(story) == .question && Self.shows(Self.mark(story)) },
            Press(.id(StoryID.Approval.card(Self.question.id).part(.deny))),
            TurnFinished(2),
            Expect("skipped: no point") { story in try Self.ask(story) == nil && !Self.shows(Self.mark(story)) },
            Send("Build it with a helper"),
            Expect("the helper's card waiting") { story in try story.activeChat().approvals.ask(agent: Self.helper) == .permission },
            Do("open the helper's tab") { story in
                DevNavProbe.openAgent(Self.helper, of: try story.activeChat(), in: try TabGroupProbe.workspace(story))
            },
            Expect("the helper's tab and the chat's tab both show the point") { story in
                Self.shows(Self.mark(story, helper: true)) && Self.shows(Self.mark(story))
            },
            Expect("the helper's footer says its card waits in the chat") { story in
                Self.shows(StoryID.AgentTab.back(Self.helper).part(.needsYou))
            },
            Snapshot("5-helper-waits"),
            Press(.id(StoryID.AgentTab.back(Self.helper))),
            Press(.id(StoryID.Approval.card(Self.helperRun.id).part(.allow))),
            TurnFinished(3),
            Expect("no point on either tab") { story in
                !Self.shows(Self.mark(story, helper: true)) && !Self.shows(Self.mark(story))
            },
            Press(.tab(1)),
            Send("Plan it"),
            TurnFinished(4),
            Expect("a plan ready to build: the point on the chat's logo, nothing turning") { story in
                let tab = try TabGroupProbe.tab(story, 0)
                return try Self.ask(story) == .planReady && Self.shows(Self.mark(story)) && StoryElement(StoryID.Tabs.tab(tab.id).part(.working)) == nil
            },
            Snapshot("6-plan-ready"),
            Command(.newBoard),
            Do("the waiting chat onto the board, the board's group folded") { story in
                let workspace = try TabGroupProbe.workspace(story)
                let chat = try Self.waiting(story)
                guard let tab = workspace.tabs.first(where: { $0.chat === chat && $0.agentID == nil }), let board = Self.board(story) else {
                    throw StoryFailure.modelMissing("the chat and the board")
                }
                workspace.attach(tab, to: board)
                workspace.toggleFold(workspace.tabGroups.member[board.id] ?? workspace.newGroup(with: board))
            },
            Expect("the folded chip lit for the waiting tile") { story in
                let groups = try TabGroupProbe.workspace(story).tabGroups
                guard let board = Self.board(story), let id = groups.member[board.id], let group = groups.groups.first(where: { $0.id == id }) else { return false }
                return group.folded && Self.shows(StoryID.TabGroups.chip(group.id).part(.lit))
            },
            HistoryShown(),
            Expect("its History row shows the point though the chat is on a board") { story in
                guard let session = try Self.waiting(story).listedId else { return false }
                return Self.shows(StoryID.History.row(session).part(.needsYou))
            },
            Snapshot("7-folded-board"),
        ]
    }
}

struct HistoryShown: Step {
    var label: String { "History open" }
    var timeout: Duration? { .seconds(10) }

    @MainActor func run(_ story: StoryContext) async throws {
        if StoryElement(StoryID.History.search.part(.open)) == nil { try await Press(.id(StoryID.Titlebar.history)).run(story) }
        try await WaitForElement(.id(StoryID.History.search.part(.open))).run(story)
    }
}

struct PointRingedOff: Step {
    var label: String { "Expect the amber point ringed off the amber spinner" }
    var timeout: Duration? { .seconds(10) }

    @MainActor func run(_ story: StoryContext) async throws {
        var found = "unread"
        do {
            try await story.until(label, timeout: .seconds(3)) {
                guard let id = NeedsYouCue.mark(story), let point = StoryElement(id)?.frame,
                    let center = Self.colors(in: CGRect(x: point.midX - 1, y: point.midY - 1, width: 2, height: 2), story).max(by: { Self.warmth($0) < Self.warmth($1) }),
                    let ring = Self.colors(in: CGRect(x: point.minX - 1.5, y: point.midY - 0.5, width: 1.5, height: 1), story)
                        .min(by: { Self.light($0) < Self.light($1) })
                else { return false }
                found = "point \(Self.hex(center)), ring \(Self.hex(ring))"
                return Self.amber(center) && Self.dark(ring)
            }
        } catch StoryFailure.timedOut {
            throw StoryFailure.expectation("the point ringed off its spinner (\(found))")
        }
    }

    static func amber(_ c: NSColor) -> Bool { c.redComponent > 0.75 && c.greenComponent > 0.6 && c.redComponent - c.blueComponent > 0.2 }
    static func dark(_ c: NSColor) -> Bool { light(c) < 0.3 }
    static func light(_ c: NSColor) -> CGFloat { max(c.redComponent, c.greenComponent, c.blueComponent) }
    static func warmth(_ c: NSColor) -> CGFloat { c.redComponent + c.greenComponent - c.blueComponent }
    static func hex(_ c: NSColor) -> String { String(format: "#%02X%02X%02X", Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255)) }

    @MainActor static func colors(in rect: CGRect, _ story: StoryContext) -> [NSColor] {
        guard let frame = story.window?.contentView?.superview else { return [] }
        let spot = CGRect(x: rect.minX, y: frame.isFlipped ? frame.bounds.height - rect.maxY : rect.minY, width: rect.width, height: rect.height)
        guard frame.bounds.contains(spot), let rep = frame.bitmapImageRepForCachingDisplay(in: spot) else { return [] }
        frame.cacheDisplay(in: spot, to: rep)
        return (0..<rep.pixelsWide).flatMap { x in (0..<rep.pixelsHigh).compactMap { y in rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) } }
    }
}
