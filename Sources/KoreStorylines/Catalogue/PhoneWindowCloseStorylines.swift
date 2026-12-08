import AppKit
import Foundation
import KoreLink
import KoreUI
import src

// A phone closes a Mac window (`window.close`, owner 0.3.11: "closing a Mac window from the phone
// doesn't work", logged ok while the window stayed). The phone hears done only once the window
// has closed, as its own close button closes it; a working chat makes it ask (`confirm.close`)
// and force closes it then. A box's window on this Mac closes the same way.

/// What the phone heard, by ask.
@MainActor
final class PhoneHeard {
    var answers: [String: String] = [:]
    weak var window: Workspace?
    var id: String?
}

enum PhoneClose {
    @MainActor static func heard(_ story: StoryContext) -> PhoneHeard { story.stash(PhoneHeard.self) { PhoneHeard() } }

    /// The window the phone closes: the other folder's (or a box's).
    static func pick(_ label: String, _ workspace: @escaping @MainActor @Sendable (StoryContext) throws -> Workspace) -> Do {
        Do("The phone sees \(label)") { story in
            let picked = try workspace(story)
            let heard = heard(story)
            heard.window = picked
            heard.id = LinkWindowStory.id(picked)
            guard LinkWindowStory.shown.contains(LinkWindowStory.id(picked)) else { throw StoryFailure.expectation("the phone's windows don't list it") }
        }
    }

    /// The phone's `window.close` for it, `force` or not.
    static func ask(_ key: String, force: Bool = false) -> BoxStep {
        BoxStep("The phone closes it" + (force ? ", with force" : "")) { story in
            let heard = heard(story)
            guard let id = heard.id else { throw StoryFailure.modelMissing("the window the phone sees") }
            heard.answers[key] = await LinkWindowStory.close(id, force: force)
        }
    }

    static func answered(_ key: String, _ code: String) -> Expect {
        Expect("the phone hears “\(code)”", found: { heard($0).answers[key] ?? "nothing" }) { heard($0).answers[key] == code }
    }

    /// Gone from the screen and from the phone's windows.
    static func gone() -> Expect {
        Expect(
            "the window closed, and the phone's windows don't list it", timeout: .seconds(5),
            found: { story in
                let heard = heard(story)
                return "closed=\(heard.window?.isClosed.description ?? "gone") visible=\(heard.window?.window?.isVisible.description ?? "-") listed=\(LinkWindowStory.shown.contains(heard.id ?? ""))"
            }
        ) { story in
            let heard = heard(story)
            return heard.window?.isClosed != false && heard.window?.window?.isVisible != true && !LinkWindowStory.shown.contains(heard.id ?? "")
        }
    }

    static func open() -> Expect {
        Expect("the window still open", found: { "closed=\(heard($0).window?.isClosed.description ?? "gone")" }) { story in
            heard(story).window?.isClosed == false && heard(story).window?.window?.isVisible == true
        }
    }

    static let other: @MainActor @Sendable (StoryContext) throws -> Workspace = { story in try TabPaste.windows(story).otherWorkspace() }
}

/// Another folder's window, closed from the phone: done, and the window's gone. Opened again (the
/// same folder, the same window id) and closed from the phone again: that one goes too.
final class PhoneClosesWindow: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }

    override func steps() -> [any Step] {
        super.steps() + [
            OpenOtherWindow(),
            PhoneClose.pick("the other window", PhoneClose.other),
            PhoneClose.ask("first"),
            PhoneClose.answered("first", "ok"),
            PhoneClose.gone(),
            OpenOtherWindow(),
            PhoneClose.pick("it, opened again", PhoneClose.other),
            PhoneClose.ask("again"),
            PhoneClose.answered("again", "ok"),
            PhoneClose.gone(),
            Expect("the storyline's own window open") { $0.app.workspace?.isClosed == false && $0.window?.isVisible == true },
        ]
    }
}

/// A chat working in the other window: the phone's close asks (`confirm.close`) and the window and
/// its turn stay; with force it closes, and the chat ends.
final class PhoneClosesBusyWindow: ChatStoryline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var script: CLIScript { CLIScript(turns: [[.startTurn, .stream(.answer, "Working on it."), .wait(.interrupt)]]) }

    final class Started { weak var chat: Chat? }

    override func steps() -> [any Step] {
        let provider = variant.provider ?? "claude"
        let started: @MainActor @Sendable (StoryContext) -> Started = { $0.stash(Started.self) { Started() } }
        let backend: @MainActor @Sendable (StoryContext) -> ScriptedBackend? = { story in
            started(story).chat.flatMap { ScriptedWorld.shared.backend(session: $0.sessionId) }
        }
        return super.steps() + [
            OpenOtherWindow(),
            Do("A chat there, working") { story in
                guard let chat = try PhoneClose.other(story).linkStartChat(provider: provider, model: nil, board: nil, section: nil, group: nil) else {
                    throw StoryFailure.other("no chat started there")
                }
                started(story).chat = chat
                chat.draft = "Keep going"
                chat.send()
            },
            Expect("its turn running", timeout: .seconds(10)) { started($0).chat?.isBusy == true },
            PhoneClose.pick("the other window", PhoneClose.other),
            PhoneClose.ask("plain"),
            PhoneClose.answered("plain", "confirm.close"),
            PhoneClose.open(),
            Expect("its turn still running") { started($0).chat?.isBusy == true && backend($0)?.closed == false },
            PhoneClose.ask("force", force: true),
            PhoneClose.answered("force", "ok"),
            PhoneClose.gone(),
            Expect("the chat ended with it", timeout: .seconds(5), found: { "backend closed=\(backend($0)?.closed.description ?? "none")" }) { backend($0)?.closed == true },
        ]
    }
}

/// A box's window open on this Mac is the box's (owner, 2026-12-06: a device's windows never show
/// as another device's): the phone lists it under the box, from the box's own link, not under
/// this Mac, and a close sent to this Mac for it changes nothing here.
final class PhoneClosesBoxWindow: Storyline {
    override class var tags: Set<Tag> { [.chat, .gate] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let spec = DriveBoxSpec(alias: "phone-close", folder: "/home/me/site", files: ["/home/me/site/notes.txt": "first\n"])
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        return [
            BoxStep("Open the box folder's window, linked") { try await box($0).open($0) },
            Do("The phone doesn't see the box's window under this Mac") { story in
                let picked = try box(story).workspace()
                let heard = PhoneClose.heard(story)
                heard.window = picked
                heard.id = LinkWindowStory.id(picked)
                guard !LinkWindowStory.shown.contains(LinkWindowStory.id(picked)) else { throw StoryFailure.expectation("this Mac lists the box's window as its own") }
            },
            PhoneClose.ask("box"),
            PhoneClose.answered("box", "gone.window"),
            PhoneClose.open(),
        ]
    }
}
