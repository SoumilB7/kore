import Foundation
import KoreCore
import KoreLink
import KoreUI
import src

/// Arsenal closes windows (the owner via Kore-main, for 0.3.12). A chat at Act device opens a helper
/// in another folder's window; the helper does its work; at Act unlimited the chat closes it by its
/// short id, and the window, all the chat's own, goes with its last tab. A window the owner opened
/// stays theirs below Act device: its last tab's close and `kore window close` are refused, and it
/// stays open.
final class ArsenalWindowClose: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel, .gate] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    /// A folder of this run's for a window (its own per variant: a closed window's workspace can
    /// stay in `Workspace.all`).
    static func folder(_ story: StoryContext, _ name: String) throws -> URL {
        let folder = story.outputs.appendingPathComponent("\(name)-\(story.folder.lastPathComponent)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The open window on `path`, if one is.
    @MainActor static func window(_ path: String) -> Workspace? {
        Workspace.all.allObjects.first { $0.window != nil && !$0.isClosed && $0.folder.standardizedFileURL.path == path }
    }

    /// The helper `kore new --folder` opened: its window's one chat, opened by a.
    private struct Helper: Step {
        var label: String { "the helper's window, its one tab a's" }
        var timeout: Duration? { .seconds(20) }

        @MainActor func run(_ story: StoryContext) async throws {
            let cast = AgentCast.of(story)
            let path = try require2(cast.otherFolder, "the helper's folder")
            let workspace = try await story.wait("its window") { ArsenalWindowClose.window(path) }
            let helper = try await story.wait("its chat") { workspace.tabs.count == 1 ? workspace.tabs[0].chat : nil }
            guard helper.opener?.by == Workspace.openerKey(try cast.chat("a")) else { throw StoryFailure.expectation("the helper's opener isn't a") }
            cast.chats["h"] = helper
        }
    }

    /// A chat's turn ended with its answer shown.
    private struct Answered: Step {
        let role: String
        var label: String { "“\(role)” did its work" }
        var timeout: Duration? { .seconds(60) }

        @MainActor func run(_ story: StoryContext) async throws {
            let chat = try AgentCast.of(story).chat(role)
            try await story.until("its answer", timeout: timeout) { !chat.isBusy && chat.transcript.entries.count >= 2 && chat.queuedCount == 0 }
        }
    }

    /// The owner's own window on another folder, a chat in it they started, its Arsenal at Read.
    private struct OwnersWindow: Step {
        var label: String { "the owner's window, a chat of theirs in it" }
        var timeout: Duration? { .seconds(20) }

        @MainActor func run(_ story: StoryContext) async throws {
            guard let model = AppModel.shared else { throw StoryFailure.other("the app model isn't up") }
            let folder = try ArsenalWindowClose.folder(story, "owners")
            model.openFolder(folder)
            let path = folder.standardizedFileURL.path
            let workspace = try await story.wait("its window") { ArsenalWindowClose.window(path) }
            guard workspace.start(provider: story.variant?.provider ?? "claude", model: nil) else { throw StoryFailure.modelMissing("the provider") }
            let cast = AgentCast.of(story)
            let users = try await story.wait("its chat") { workspace.activeTab.chat }
            // Its Arsenal at Read (Codex's in Full access first): another folder's chat sees it only so.
            if users.provider == .codex { users.storySetMode("fullAccess") }
            Arsenal.shared.choose(.watch, users)
            guard users.arsenal == .watch else { throw StoryFailure.expectation("the owner's chat's Arsenal isn't on") }
            cast.chats["u"] = users
            cast.otherFolder = path
        }
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/kwc-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let codex = variant == .codex
        let a = KoreCaller.chat("a")
        return super.steps() + [
            Do("a's chat, at a socket of this run's, Arsenal allowed") { story in
                let cast = AgentCast.of(story)
                cast.directory = directory
                cast.chats["a"] = try story.activeChat()
                AgentChannel.directory = directory
                AgentGrants.stopAll()
                ArsenalMemory.clear()
                Arsenal.shared.setAllowed(true)
            },
            SendTo("a", "hello"), TurnsDone("a", 1),
        ] + (codex ? [Do("a in Codex's Full access") { story in try AgentCast.of(story).chat("a").storySetMode("fullAccess") }] : []) + [
            Do("a at Act device, the helper's folder made") { story in
                Arsenal.shared.choose(.device, try AgentCast.of(story).chat("a"))
                AgentCast.of(story).otherFolder = try Self.folder(story, "helper").standardizedFileURL.path
            },
            KoreAs(["new", "--folder", "{d.folder}", "--silent"], a, "a helper in another folder's window") { status, out, _ in
                status == 0 && out.contains("Opened")
            },
            Helper(),
            KoreAs(["send", "{h}", "do the work"], a, "the helper's work") { status, _, _ in status == 0 },
            Answered(role: "h"),

            // Its work done: closed at Act unlimited, and the window, all a's, goes with its last tab.
            Do("a at Act unlimited") { story in Arsenal.shared.choose(.drive, try AgentCast.of(story).chat("a")) },
            KoreAs(["close", "{h}"], a, "the helper closed, its window with it") { status, out, _ in
                status == 0 && out.contains("its window's last tab") && out.contains("window.")
            },
            Expect("the helper's window is gone") { story in
                AgentCast.of(story).otherFolder.map { Self.window($0) == nil } ?? false
            },

            // The owner's window: theirs below Act device.
            OwnersWindow(),
            KoreAs(["close", "{u}"], a, "the owner's last tab: refused", status: 1, says: "in a window this chat didn't open all of"),
            KoreAs(["window", "close", "{d.folder}"], a, "the owner's window: refused", status: 5, says: "tabs this chat didn't open"),
            Expect("the owner's window stays, their chat in it") { story in
                let cast = AgentCast.of(story)
                guard let path = cast.otherFolder, let window = Self.window(path) else { return false }
                return window.tabs.contains { $0.chat === (try? cast.chat("u")) }
            },
            Do("the owner closes it") { story in
                AgentCast.of(story).otherFolder.flatMap(Self.window)?.window?.close()
            },
        ]
    }
}

/// `value`, or a failure naming `what`.
private func require2<T>(_ value: T?, _ what: String) throws -> T {
    guard let value else { throw StoryFailure.modelMissing(what) }
    return value
}
