import AppKit
import HostClient
import KoreUI

/// A box's link comes up and goes while two windows are open: both windows' title icons say so
/// at once, whichever held the link. Devices reads the box through its live link as Kore reads
/// any (`Devices.facts(forBox:)`), so a window that drew the box offline before the link was held
/// has to draw it again when it is.
final class BoxStatusEveryWindow: ChatStoryline {
    static let alias = "status-box"
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            DevicesSetUp(on: true),
            Do("Devices reads \(Self.alias) through its live link") { story in
                let devices = Devices.shared
                devices.boxes = { [devices.facts(forBox: Self.alias)] }
                devices.changed()
                _ = story.stash(BoxStatusReset.self) { BoxStatusReset() }
            },
            OpenSecondChat(),
            Self.both("say \(Self.alias) is offline") { $0.contains(Self.alias) && !$0.contains("connected") },
            Do("\(Self.alias)'s link comes up, held from outside both windows") { story in
                driveBox(story, DriveBoxSpec(alias: Self.alias, folder: "/home/me/status")).connection.retain()
            },
            Self.both("say \(Self.alias) is connected") { $0.contains(Self.alias) && $0.contains("connected") },
            Do("\(Self.alias)'s link goes") { story in
                driveBox(story, DriveBoxSpec(alias: Self.alias, folder: "/home/me/status")).connection.release()
            },
            Self.both("say \(Self.alias) is offline again") { $0.contains(Self.alias) && !$0.contains("connected") },
        ]
    }

    /// Both windows' title icons, as each last drew its line.
    static func both(_ what: String, _ holds: @escaping @MainActor (String) -> Bool) -> Expect {
        Expect("both windows' title icons \(what)", found: { story in Self.lines(story).map { "“\($0)”" }.joined(separator: " and ") }) { story in
            let drawn = Self.lines(story)
            return drawn.count == 2 && drawn.allSatisfy(holds)
        }
    }

    /// Each window's title icon line, first window then second.
    private static func lines(_ story: StoryContext) -> [String] {
        [story.window, OpenSecondChat.window(story)].compactMap { $0 }.map { NetIconStory.line(in: $0) ?? "nothing drawn" }
    }
}

/// The box's link is forgotten after, so no later storyline finds it held.
private final class BoxStatusReset: StoryFinishing {
    func finish() { HostConnection.forget(BoxStatusEveryWindow.alias) }
}
