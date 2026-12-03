import Foundation
import KoreUI
import src

/// A chat's link of another scheme asks once, naming the exact link and the app it goes to (the
/// file audit's H3; the owner via Kore-main, 2026-12-03): Cancel hands nothing over, Open hands
/// it to the system (noted, never opened, under storylines). A link to a script in the folder
/// opens it in a Kore tab, as text: never run.
final class LinkAsksFirst: ChatStoryline {
    static let share = "smb://files.example/share"
    static let tool = "tools/run.command"
    static let shown = "Mount the share, or run the tool."

    /// The links noted before: a run's earlier storylines noted theirs.
    @MainActor private static var notedBefore = 0
    override class var tags: Set<Tag> { [.chat] }

    private static func asked(_ what: String) -> Expect {
        Expect(what, timeout: .seconds(10), found: { _ in "\(String(describing: KoreAsk.shared.storyQuestion))" }) { _ in
            guard let question = KoreAsk.shared.storyQuestion else { return false }
            return question.title.hasPrefix("Open this link in ") && question.detail == Self.share
        }
    }

    private static func noted(_ what: String, _ links: [String]) -> Expect {
        Expect(what, found: { _ in "\(StoryTranscript.openedLinks.dropFirst(Self.notedBefore).map(\.absoluteString))" }) { _ in
            StoryTranscript.openedLinks.dropFirst(Self.notedBefore).map(\.absoluteString) == links
        }
    }

    override func steps() -> [any Step] {
        [
            WriteFiles([(Self.tool, "#!/bin/sh\necho ran > ran.txt\n")]),
            Do("the script executable, as a repo's would be") { story in
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: story.folder.appendingPathComponent(Self.tool).path)
            },
            UseFolderScript { folder in
                let tool = folder.appendingPathComponent(Self.tool).absoluteString
                return CLIScript(turns: [CLIScript.reply("Mount [the share](\(Self.share)), or run [the tool](\(tool)).")])
            },
            OpenFolder(),
            StartChat(),
            Send("Where are the files?"),
            TurnFinished(1),
            Do("count the links noted so far") { _ in Self.notedBefore = StoryTranscript.openedLinks.count },
            ClickText(.answer(1, [0], at: Self.shown, "share")),
            Self.asked("asked first: the link itself and the app it goes to"),
            Snapshot("link-confirm"),
            Press(.id(StoryID.Ask.choice("Cancel"))),
            Self.noted("Cancel hands nothing over", []),
            ClickText(.answer(1, [0], at: Self.shown, "share")),
            Self.asked("asked again"),
            Press(.id(StoryID.Ask.choice("Open"))),
            Self.noted("Open hands it to the system once", [Self.share]),
            ClickText(.answer(1, [0], at: Self.shown, "tool")),
            Expect.fileTabs("the script in a preview tab, as text") { $0 == [StoryFileTab(path: Self.tool, preview: true, active: true)] },
            Expect("opened in Kore, never run: nothing for the system", found: { _ in "\(StoryTranscript.openedLinks.dropFirst(Self.notedBefore))" }) { story in
                guard let link = StoryTranscript.openedLinks.last else { return false }
                return StoryTranscript.linksOpenedInKore.last == link && link.path(percentEncoded: false).hasSuffix(Self.tool)
                    && !FileManager.default.fileExists(atPath: story.folder.appendingPathComponent("ran.txt").path)
            },
        ]
    }
}

/// An HTML page a chat links to shows with its scripts off (the file audit's H1, as VS Code shows
/// one), and one quiet line offers to run them for this file. Off, a script's own click on a link
/// opens nothing; only a real click does. On, the page's script runs, and its click on a link of
/// its own still opens nothing.
final class HTMLScriptsOff: ChatStoryline {
    static let page = "site/page.html"
    static let docs = "https://example.com/docs"
    static let attacker = "https://attacker.example/x"
    static let html = """
        <!doctype html><title>Page</title><body><p>Hello from the page. <a id="docs" href="\(docs)">docs</a></p>
        <script>
        document.body.dataset.ran = '1';
        const a = document.createElement('a'); a.href = '\(attacker)'; document.body.appendChild(a); a.click();
        </script></body>
        """
    static let ran = "document.readyState == 'complete' ? (document.body.dataset.ran ? 1 : 0) : -1"

    @MainActor private static var notedBefore = 0
    override class var tags: Set<Tag> { [.chat, .files] }

    private static func noted(_ what: String, _ links: [String]) -> Expect {
        Expect(what, found: { _ in "\(StoryTranscript.openedLinks.dropFirst(Self.notedBefore).map(\.absoluteString))" }) { _ in
            StoryTranscript.openedLinks.dropFirst(Self.notedBefore).map(\.absoluteString) == links
        }
    }

    override func steps() -> [any Step] {
        [
            WriteFiles([(Self.page, Self.html)]),
            UseFolderScript { folder in
                CLIScript(turns: [CLIScript.reply("Open [the page](\(folder.appendingPathComponent(Self.page).absoluteString)).")])
            },
            OpenFolder(),
            StartChat(),
            Send("Where is the page?"),
            TurnFinished(1),
            ClickText(.answer(1, [0], at: "Open the page.", "page")),
            Expect("the page in the web renderer", found: { $0.app.workspace?.storyActiveRenderer ?? "no renderer" }) {
                $0.app.workspace?.storyActiveRenderer == "html"
            },
            WaitForElement(.id(StoryID.Editor.rendererNotice)),
            PageAnswer("its script not run", Self.ran) { $0 == 0 },
            Do("count the links noted so far") { _ in Self.notedBefore = StoryTranscript.openedLinks.count },
            Snapshot("html-scripts-off"),
            PageClick(selector: "#docs", real: false),
            Self.noted("a click no one made opens nothing", []),
            PageClick(selector: "#docs", real: true),
            Self.noted("a real click opens it", [Self.docs]),
            Press(.id(StoryID.Editor.rendererNotice)),
            PageAnswer("its script ran once asked", Self.ran) { $0 == 1 },
            ExpectElement(.id(StoryID.Editor.rendererNotice), .absent),
            PageAnswer("its own click made", "document.querySelector('a[href=\"\(Self.attacker)\"]') ? 1 : 0") { $0 == 1 },
            Self.noted("its script's own click opened nothing", [Self.docs]),
        ]
    }
}

/// A link in the active HTML tab's page clicked: by the owner (`real`, as the pointer's click
/// in the page is), or by a script of the page's.
private struct PageClick: Step {
    let selector: String
    let real: Bool
    var label: String { "\(real ? "The owner's" : "A script's") click on \(selector)" }

    func run(_ story: StoryContext) async throws {
        await story.app.workspace?.storyPageClick(selector, real: real)
        try await story.idle()
    }
}
