import Foundation
import Testing

@testable import KoreUI
@testable import src

/// Owner, 0.3.14: a fork keeps its original's context wheel and auto-compact point ("I want it to
/// be same as what the chat it cloned from"). A fork opens before its CLI has a session: its
/// wheel shows from the start, filled as its original's, the same point marked, no click yet.
@Suite("a fork's context wheel") @MainActor
struct ForkContextTests {
    private func reading(_ chat: Chat, _ used: Int, _ window: Int) {
        chat.context.apply(.contextUsage(ContextUsage(used: used, window: window, autoCompacts: true, at: Date())))
    }

    private func expectFilledAsItsOriginal(_ fork: Chat, point: Double) {
        #expect(fork.sessionId == nil)
        #expect(fork.showsContext, "the wheel shows before the fork's first message")
        #expect(fork.context.fraction == 0.85)
        #expect(fork.context.usage?.window == 200_000)
        #expect(fork.context.usage?.approximate == true, "Kore's reading until the fork's own")
        #expect(fork.context.threshold == point)
        #expect(!fork.canCompact, "nothing of its own to compact before it starts")
    }

    /// A box chat's fork (`box.forkChat`), for each CLI, and an agent's (`kore_fork`: Arsenal off).
    @Test(arguments: [Provider.claude, Provider.codex])
    func aBoxChatsForkOpensWithItsOriginalsWheelAndPoint(_ provider: Provider) throws {
        let box = BoxBinding(alias: "devbox", folder: "/home/me/app")
        let workspace = Workspace(folder: box.folderURL, restore: false, box: box)
        let original = box.newChat(provider)
        let tab = ChatTab()
        tab.chat = original
        workspace.tabs = [tab]
        reading(original, 170_000, 200_000)
        original.setAutoCompact(70)
        let fork = try #require(workspace.fork(original, .pending(ForkPoint(from: "s1", at: "m2")), text: "two"))
        expectFilledAsItsOriginal(fork, point: 0.7)
        let agents = try #require(workspace.fork(original, .pending(ForkPoint(from: "s1", at: "m2")), text: "", arsenal: false))
        expectFilledAsItsOriginal(agents, point: 0.7)
        // The original is as it was.
        #expect(original.context.usage?.approximate == false && original.context.fraction == 0.85)
    }

    /// A fork from the first message has nothing before it: its wheel shows, empty, with the point.
    @Test func aForkFromTheFirstMessageShowsAnEmptyWheelWithThePoint() throws {
        let workspace = Workspace(folder: URL(fileURLWithPath: "/tmp/kore-fork-context"), restore: false)
        let original = Chat(provider: .claude, folder: workspace.folder)
        let tab = ChatTab()
        tab.chat = original
        workspace.tabs = [tab]
        reading(original, 170_000, 200_000)
        original.setAutoCompact(80)
        let fork = try #require(workspace.fork(original, .fresh, text: "one"))
        #expect(fork.showsContext)
        #expect(fork.context.usage == nil)
        #expect(fork.context.threshold == 0.8)
        #expect(!fork.canCompact)
    }

    /// A chat that isn't a fork shows its wheel only once it has a session, as before.
    @Test func aNewChatsWheelWaitsForItsSession() {
        let chat = Chat(provider: .claude, folder: URL(fileURLWithPath: "/tmp/kore-fork-context"))
        #expect(!chat.showsContext)
    }

    /// Owner, 0.3.14: "even the model, and its thinking type and mode": shown as its original's
    /// from the start (not its CLI's defaults until it says), and started on them.
    @Test(arguments: [Provider.claude, Provider.codex])
    func aForkShowsItsOriginalsModelEffortAndModeFromTheStart(_ provider: Provider) throws {
        let workspace = Workspace(folder: URL(fileURLWithPath: "/tmp/kore-fork-context"), restore: false)
        let original = Chat(provider: provider, folder: workspace.folder, modeMemory: ModeMemory(defaults: nil))
        let tab = ChatTab()
        tab.chat = original
        workspace.tabs = [tab]
        let models = [ModelOption(id: "m-big", name: "Big", resolved: "m-big", efforts: ["low", "medium", "high"])]
        original.controls.carried(model: "m-big", effort: "high", models: models)
        let mode = provider.modes[1].id
        original.controls.mode = mode
        let fork = try #require(workspace.fork(original, .fresh, text: "one"))
        #expect(fork.controls.modelId == "m-big" && fork.controls.modelLabel == "Big" && fork.controls.effortLabel == "High")
        #expect(fork.launchModel == "m-big" && fork.launchEffort == "high" && fork.controls.mode == mode)
        // Picked before its CLI starts: the CLI starts on the pick.
        fork.setEffort("low")
        #expect(fork.launchEffort == "low")
    }

    /// Where a copy lands, a model or effort its CLI there doesn't have gives way to the nearest,
    /// said in one line; an unlisted CLI takes them as they came.
    @Test func aCarriedModelOrEffortGivesWayToTheNearestAndSaysSo() {
        let models = [
            ModelOption(id: "opus", name: "Opus", resolved: "opus", efforts: ["low", "medium", "high", "max"]),
            ModelOption(id: "sonnet", name: "Sonnet", resolved: "sonnet", efforts: ["low", "medium", "high"]),
        ]
        let same = CarriedControls.fitted(model: "opus", effort: "max", among: models, place: "on devbox")
        #expect(same.model == "opus" && same.effort == "max" && same.notes.isEmpty)
        let lower = CarriedControls.fitted(model: "sonnet", effort: "max", among: models, place: "on devbox")
        #expect(lower.model == "sonnet" && lower.effort == "high" && lower.notes == ["Max isn't on Sonnet · High"])
        let gone = CarriedControls.fitted(model: "gpt-x", effort: "high", among: models, place: "on devbox")
        #expect(gone.model == nil && gone.effort == "high" && gone.notes == ["gpt-x isn't on devbox · on the default model"])
        let unlisted = CarriedControls.fitted(model: "gpt-x", effort: "xhigh", among: [], place: "on this Mac")
        #expect(unlisted.model == "gpt-x" && unlisted.effort == "xhigh" && unlisted.notes.isEmpty)
    }
}
