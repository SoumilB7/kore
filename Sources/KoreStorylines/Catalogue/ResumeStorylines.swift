import AppKit
import Foundation
import KoreCore
import KoreUI
import src

/// Resume after a close (the owner via Kore-main, 2026-11-24; a central popup, 2026-12-02): chats
/// mid-turn, and one whose sub-agent runs on after its turn; the window closes under them.
/// Reopened, one central Kore popup over the dimmed window offers them, once: a row per chat and
/// what it was doing, ticked (one chat is just named), All · None, Not now and Resume ("Resume
/// with sub-agents" while a ticked chat had them). Resume sends each ticked chat its note, as if
/// typed. Not now, Esc or a click beside it sends nothing, and it doesn't come back.
class WorkResumeStoryline: ChatStoryline {
    override class var isFamily: Bool { self == WorkResumeStoryline.self }
    override class var tags: Set<Tag> { [.chat, .gate] }
    /// A chat's turn runs on until it's stopped.
    override class var script: CLIScript { working }
    static let working = CLIScript(turns: [[.startTurn, .stream(.answer, "Working on it."), .wait(.interrupt)]])

    /// A chat's turn starts a helper in the background and ends; the helper runs on.
    static let helper = CLIScript(turns: [[
        .startTurn, AgentMapStories.spawn("scan", "Scan the logs", background: true), .stream(.answer, "A helper is scanning."), .finishTurn(.completed),
    ]])

    /// What a chat says once it's going again.
    static let after = CLIScript(turns: [CLIScript.reply("On it.")])

    @MainActor static func workspace(_ story: StoryContext) throws -> Workspace {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the window") }
        return workspace
    }

    /// The messages a chat's CLI was sent since the window reopened.
    @MainActor static func sent(_ story: StoryContext, tab index: Int) throws -> [String] {
        let workspace = try workspace(story)
        guard index < workspace.tabs.count, let session = workspace.tabs[index].chat?.sessionId else { return [] }
        return ScriptedWorld.shared.backend(session: session)?.log.compactMap { call -> String? in
            if case .send(let text) = call { text } else { nil }
        } ?? []
    }

    /// The saved tabs' notes, as the window's save has them now (Kore could crash here).
    @MainActor static func notes(_ story: StoryContext) throws -> [[String: Any]?] {
        let data = try workspace(story).storySaved()
        let saved = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (saved?["tabs"] as? [[String: Any]] ?? []).map { $0["working"] as? [String: Any] }
    }

    /// The popup's rows, ticks and choices, for a failure's message.
    @MainActor static func popup() -> String {
        "\(KoreAsk.storyOpen ?? "none"): \(KoreAsk.storyTitle ?? "") | \(KoreAsk.storyDetail ?? "") | \(KoreAsk.storyRows) \(KoreAsk.storyTicks) \(KoreAsk.storyTitledChoices)"
    }

    /// `chats` chats working as the window closes, the last of them (with `helper`) through a
    /// sub-agent left running after its turn; reopened, the popup up.
    func setUp(chats: Int, helper: Bool) -> [any Step] {
        let plain = helper ? chats - 1 : chats
        var steps: [any Step] = [Do("Kore started by its installer (its windows are kept)") { _ in
            Workspace.storyLaunch = ["KORE_BUILD_SHA": "6d23295", "KORE_RELEASE_TAG": "v0.3.9", "KORE_SIGN_IDENTITY": "Kore"]
        }] + super.steps() + [
            Send("Fix the build"),
            Expect("the first chat working") { story in try story.activeChat().isBusy },
        ]
        for n in stride(from: 2, through: plain, by: 1) {
            steps += [UseScript(Self.working), OpenTabs(1), Send("Task \(n)"), Expect("chat \(n) working") { story in try story.activeChat().isBusy }]
        }
        if helper {
            steps += [
                UseScript(Self.helper), OpenTabs(1), Send("Scan the logs"), TurnFinished(1),
                Expect("the last chat's turn over, its helper running") { story in
                    let chat = try story.activeChat()
                    return !chat.isBusy && chat.isWorking
                },
            ]
        }
        return steps + [
            Expect("the save notes what's working, as a crash would leave it", found: { story in (try? Self.notes(story)).map { "\($0)" } }) { story in
                let notes = try Self.notes(story)
                guard notes.count == chats, notes.allSatisfy({ $0 != nil }) else { return false }
                return !helper || (notes[chats - 1]?["agents"] as? Int) == 1
            },
            UseScript(Self.after),
            Do("the CLIs list the chats, as real ones list theirs") { story in
                let workspace = try Self.workspace(story)
                for chat in workspace.tabs.compactMap(\.chat) {
                    guard let id = chat.sessionId else { throw StoryFailure.modelMissing("a chat's session") }
                    ScriptedWorld.shared.list(id, provider: chat.provider.id, folder: workspace.folder, title: chat.title)
                }
            },
            Do("Close the window") { story in story.window?.close() },
            Expect("the window closed") { story in story.app.workspace?.window?.isVisible != true },
            OpenFolder(),
            Expect("the window's lists read") { story in try Self.workspace(story).storyListsLoaded },
            WaitForElement(.id(StoryID.Ask.card)),
            Expect("the popup is Resume's", found: { _ in Self.popup() }) { _ in KoreAsk.storyOpen == "resume" },
        ]
    }

    /// The popup gone, and the window opened again: it doesn't come back.
    func notAgain() -> [any Step] {
        [
            ExpectElement(.id(StoryID.Ask.card), .absent),
            // A chat not started again since the reopen still shows its last CLI's sends: none is the note.
            Expect("the offer gone, no chat sent the note", found: { story in
                "offer \((try? Self.workspace(story).resumeOffer.map { "\($0.items.count)" }) ?? "?"), sent \((try? Self.workspace(story).tabs.indices.map { (try? Self.sent(story, tab: $0)) ?? [] }) ?? [])"
            }) { story in
                let workspace = try Self.workspace(story)
                let note = Workspace.resumeText(agents: 0, commands: 0)
                return try workspace.resumeOffer == nil && workspace.tabs.indices.allSatisfy { try !Self.sent(story, tab: $0).contains { $0.hasPrefix(note) } }
            },
            Do("Close the window again") { story in story.window?.close() },
            Expect("the window closed") { story in story.app.workspace?.window?.isVisible != true },
            OpenFolder(),
            Expect("the window's lists read") { story in try Self.workspace(story).storyListsLoaded },
            Expect("no popup the next time", found: { _ in Self.popup() }) { story in
                guard try Self.workspace(story).window?.isVisible == true else { return false }
                return try Self.workspace(story).resumeOffer == nil && KoreAsk.storyOpen == nil
            },
        ]
    }
}

/// Three chats, the last with a sub-agent: every row ticked, "Resume with sub-agents"; the
/// sub-agent's chat unticked, it reads "Resume", and only the ticked two are sent their note.
final class ResumeAfterClose: WorkResumeStoryline {
    override func steps() -> [any Step] {
        setUp(chats: 3, helper: true) + [
            Expect("three rows, ticked, what each was doing; Resume with sub-agents", found: { _ in Self.popup() }) { _ in
                KoreAsk.storyTitle == "Resume 3 chats that were working?" && KoreAsk.storyTicks == [true, true, true]
                    && KoreAsk.storyRows.count == 3 && KoreAsk.storyTitledChoices == ["Not now", "Resume with sub-agents"]
                    && KoreAsk.storyDetail?.contains("Kore closed at") == true
            },
            Snapshot("resume-popup-3"),
            PressAskRow(index: 2),
            Expect("unticked: Resume", found: { _ in Self.popup() }) { _ in
                KoreAsk.storyTicks == [true, true, false] && KoreAsk.storyTitledChoices == ["Not now", "Resume"]
            },
            Snapshot("resume-popup-3-unticked"),
            Press(.id(StoryID.Ask.choice("Resume"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("the two ticked chats sent their note, as typed; not the third", found: { story in (0..<3).map { "\((try? Self.sent(story, tab: $0)) ?? [])" }.joined(separator: " ") }) { story in
                let plain = Workspace.resumeText(agents: 0, commands: 0)
                return try Self.sent(story, tab: 0) == [plain] && Self.sent(story, tab: 1) == [plain] && Self.sent(story, tab: 2).isEmpty
            },
            Expect("the offer gone, the chats' tabs still here") { story in
                let workspace = try Self.workspace(story)
                return workspace.resumeOffer == nil && workspace.tabs.compactMap(\.chat).count == 3
            },
            Snapshot("resumed"),
        ]
    }
}

/// One chat: its row just names it (no tick, no All · None), and Resume sends its note.
final class ResumeOneChat: WorkResumeStoryline {
    override func steps() -> [any Step] {
        setUp(chats: 1, helper: false) + [
            Expect("one row, no tick; Resume", found: { _ in Self.popup() }) { _ in
                KoreAsk.storyTitle == "Resume the chat that was working?" && KoreAsk.storyRows.count == 1
                    && KoreAsk.storyTitledChoices == ["Not now", "Resume"]
            },
            ExpectElement(.id(StoryID.Ask.all), .absent),
            Snapshot("resume-popup-1"),
            Press(.id(StoryID.Ask.choice("Resume"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("the chat sent its note") { story in try Self.sent(story, tab: 0) == [Workspace.resumeText(agents: 0, commands: 0)] },
        ]
    }
}

/// Twelve chats: about six rows show and the list scrolls inside the card; None leaves Resume
/// off, All ticks them again, and Resume sends each its note.
final class ResumeManyChats: WorkResumeStoryline {
    override func steps() -> [any Step] {
        setUp(chats: 12, helper: false) + [
            Expect("twelve rows, all ticked", found: { _ in Self.popup() }) { _ in
                KoreAsk.storyTitle == "Resume 12 chats that were working?" && KoreAsk.storyTicks == Array(repeating: true, count: 12)
            },
            Expect("about six rows show; the card stays well inside the window", found: { story in
                "card \(StoryElement(StoryID.Ask.card)?.frame.map { "\($0)" } ?? "none") window \(story.window.map { "\($0.frame)" } ?? "none")"
            }) { story in
                guard let card = StoryElement(StoryID.Ask.card)?.frame, let window = story.window else { return false }
                // Six 28 pt rows, the lines above and the foot: well under twelve rows' height.
                return card.height < 28 * 9 + 160 && card.height < window.frame.height - 40
            },
            Snapshot("resume-popup-12"),
            Press(.id(StoryID.Ask.none)),
            Expect("None: nothing ticked, Resume off") { _ in KoreAsk.storyTicks.allSatisfy { !$0 } },
            Press(.id(StoryID.Ask.choice("Resume"))),
            Expect("Resume did nothing with nothing ticked") { _ in KoreAsk.storyOpen == "resume" },
            Press(.id(StoryID.Ask.all)),
            Expect("All: every row ticked") { _ in KoreAsk.storyTicks == Array(repeating: true, count: 12) },
            Press(.id(StoryID.Ask.choice("Resume"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("each chat sent its note", found: { story in "\((0..<12).map { ((try? Self.sent(story, tab: $0)) ?? []).count })" }) { story in
                try (0..<12).allSatisfy { try Self.sent(story, tab: $0) == [Workspace.resumeText(agents: 0, commands: 0)] }
            },
        ]
    }
}

/// Not now: nothing sent, and the popup doesn't come back the next time the window opens.
final class ResumeDismissed: WorkResumeStoryline {
    override func steps() -> [any Step] {
        setUp(chats: 1, helper: false) + [
            Press(.id(StoryID.Ask.choice("Not now"))),
        ] + notAgain()
    }
}

/// Esc, its keys being the popup's: the same as Not now.
final class ResumeEscaped: WorkResumeStoryline {
    override func steps() -> [any Step] {
        setUp(chats: 3, helper: true) + [
            Key(.escape),
        ] + notAgain()
    }
}

/// Presses the popup's row `index`, by its line (a chat's title, known once the popup's up).
private struct PressAskRow: Step {
    let index: Int
    var label: String { "Press the popup's row \(index + 1)" }
    var timeout: Duration? { nil }

    func run(_ story: StoryContext) async throws {
        let rows = KoreAsk.storyRows
        guard rows.indices.contains(index), let row = StoryElement(StoryID.Ask.row(rows[index])) else {
            throw StoryFailure.modelMissing("the popup's row \(index + 1)")
        }
        try await story.input.press(row)
    }
}

/// Quit asked with a chat working, through the app's own quit (`applicationShouldTerminate`),
/// then Cancel on Kore's card: nothing is marked as ending, so the note goes on following the
/// chat; only a confirmed Quit (or one with nothing to ask) keeps it as it was.
final class ResumeQuitCancelled: WorkResumeStoryline {
    override func steps() -> [any Step] {
        [Do("Kore started by its installer (its windows are kept)") { _ in
            Workspace.storyLaunch = ["KORE_BUILD_SHA": "6d23295", "KORE_RELEASE_TAG": "v0.3.9", "KORE_SIGN_IDENTITY": "Kore"]
        }] + super.steps() + [
            Send("Fix the build"),
            Expect("the chat working") { story in try story.activeChat().isBusy },
            Do("⌘Q: the app's own quit asks") { _ in
                Workspace.ending = false
                guard let delegate = NSApp.delegate else { throw StoryFailure.modelMissing("the app's delegate") }
                let reply = delegate.applicationShouldTerminate?(NSApp)
                guard reply == .terminateLater else { throw StoryFailure.expectation("the quit didn't ask: \(String(describing: reply))") }
            },
            WaitForElement(.id(StoryID.Ask.choice("Cancel"))),
            Expect("asking: nothing marked as ending yet") { _ in !Workspace.ending },
            Press(.id(StoryID.Ask.choice("Cancel"))),
            ExpectElement(.id(StoryID.Ask.card), .absent),
            Expect("Cancel: nothing marked as ending, the chat still noted as working") { story in
                guard !Workspace.ending else { return false }
                return try Self.notes(story).first.map { $0 != nil } == true && story.activeChat().isBusy
            },
        ]
    }
}
