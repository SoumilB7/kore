import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("/rename typed in a chat", .serialized)
@MainActor
struct RenameCommandTests {
    let box = BoxStateTests()

    func lists(_ commands: [SlashCommand]) -> Bool {
        commands.contains { $0.name == "rename" && $0.description == "Rename this chat" && $0.hint == "<name>" }
    }

    @Test func claudeAndCodexListRename() throws {
        let claude = try #require(Registry.provider("claude"))
        #expect(lists(claude.commands))
        let live = ClaudeBackend.commands([["name": "compact", "description": "Free up context"], ["name": "review"]])
        #expect(live.map(\.name) == ["compact", "review", "rename"])
        #expect(SlashCommand.withRename(live).count == 3)
        let codex = try #require(Registry.provider("codex"))
        #expect(lists(CodexBackend.builtinCommands) && lists(codex.commands))
    }

    @Test func aBoxChatListsRenameAsleepAndAwake() async throws {
        let (rig, hc, made) = try box.rig()
        defer { rig.finish() }
        #expect(!hc.cliRunning && lists(hc.commands))
        let chat = try #require(rig.host.live(hc))
        await chat.startOnce()
        made.last.sink.yield(.controlsLoaded(ChatControls(models: [], model: nil, effort: nil, commands: ClaudeBackend.commands([["name": "context"]]))))
        try await until { chat.controls.commands.contains { $0.name == "context" } }
        #expect(lists(hc.commands))
        made.last.sink.yield(.controlsLoaded(ChatControls(models: [], model: nil, effort: nil, commands: [SlashCommand(name: "compact", description: "", hint: "", kind: .command)])))
        try await until { hc.record.commands?.map(\.name) == ["compact"] }
        rig.host.sleep(hc)
        #expect(!hc.cliRunning && lists(hc.commands) && HostMeta.facts(hc, raise: false).commands.contains("rename"))
    }

    @Test func sendingRenameRenamesTheChatAndItsCLI() async throws {
        let (rig, hc, made) = try box.rig()
        defer { rig.finish() }
        let chat = try #require(rig.host.live(hc))
        await chat.startOnce()
        chat.draft = "/rename Release notes"
        chat.send()
        try await until { made.last.calls.contains("rename Release notes") }
        #expect(chat.title == "Release notes" && chat.draft.isEmpty)
        #expect(!made.last.calls.contains { $0.hasPrefix("send") })
        chat.draft = "/rename  "
        chat.send()
        #expect(chat.draft == "/rename " && chat.title == "Release notes")
        #expect(made.last.calls.filter { $0.hasPrefix("rename") || $0.hasPrefix("send") } == ["rename Release notes"])
        (chat.command, chat.draft) = (.rename, " ")
        chat.send()
        #expect(chat.command == .rename && chat.draft.isEmpty)
        (chat.command, chat.draft) = (nil, "/rename/rename Twice")
        chat.send()
        try await until { made.last.calls.contains("rename Twice") }
        #expect(chat.title == "Twice" && chat.draft.isEmpty && !made.last.calls.contains { $0.hasPrefix("send") })
    }

    @Test func aTypedRenameIsReadOnce() {
        #expect(SlashCommand.renameArgument("/rename x") == "x")
        #expect(SlashCommand.renameArgument("/rename/rename x") == "x")
        #expect(SlashCommand.renameArgument("/rename/rename") == "")
        #expect(SlashCommand.renameArgument("/renamed x") == nil)
        #expect(SlashCommand.renameArgument("/rename/x") == nil)
    }

    @Test func theMenuOffersRenameWhateverTheCLIListed() throws {
        for provider in ["claude", "codex"] {
            let controls = ControlsStore(provider: try #require(Registry.provider(provider)), memory: ModeMemory(defaults: nil))
            #expect(controls.commands.isEmpty && controls.offered.map { $0.name } == ["rename"])
            let review = SlashCommand(name: "review", description: "", hint: "", kind: .command)
            controls.apply(.controlsLoaded(ChatControls(models: [], model: nil, effort: nil, commands: [review])))
            #expect(controls.commands.map { $0.name } == ["review"] && controls.offered.map { $0.name } == ["review", "rename"])
        }
    }

    @Test func aPhonesRenameOnASleepingBoxChat() async throws {
        for provider in ["claude", "codex"] {
            let (rig, hc, made) = try box.rig(provider)
            defer { rig.finish() }
            let renamed = rig.host.apply(.send(chatId: hc.id, text: "/rename Device"), id: "r", control: .act, phone: true) { _ in }
            #expect(renamed?.ok == true, "\(provider)")
            #expect(hc.title == "Device" && hc.record.renamePending == true && !hc.cliRunning && made.clis.isEmpty)
            let bare = rig.host.apply(.send(chatId: hc.id, text: "/rename"), id: "b", control: .act, phone: true) { _ in }
            #expect(bare?.ok == false && bare?.message == SlashCommand.renameUsage)
            let chat = try #require(rig.host.live(hc))
            await chat.startOnce()
            try await until { made.last.calls.contains("rename Device") }
            #expect(!made.last.calls.contains { $0.hasPrefix("send") })
        }
    }

    @Test func aMacsRenameMessageOnASleepingBoxChat() async throws {
        let (rig, hc, made) = try box.rig()
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(hc.id, .send(text: "/rename Notes", files: [], queued: nil, id: nil)).ok)
        #expect(hc.title == "Notes" && hc.record.renamePending == true && made.clis.isEmpty)
        #expect(try await client.call(hc.id, .send(text: "/rename", files: [], queued: nil, id: nil)).ok == false)
    }
}
