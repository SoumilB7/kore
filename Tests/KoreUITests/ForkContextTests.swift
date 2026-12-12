import Foundation
import Testing

@testable import KoreUI
@testable import src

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
        #expect(original.context.usage?.approximate == false && original.context.fraction == 0.85)
    }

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

    @Test func aNewChatsWheelWaitsForItsSession() {
        let chat = Chat(provider: .claude, folder: URL(fileURLWithPath: "/tmp/kore-fork-context"))
        #expect(!chat.showsContext)
    }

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
        fork.setEffort("low")
        #expect(fork.launchEffort == "low")
    }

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
