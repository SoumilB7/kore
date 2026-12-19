import AppKit
import Foundation
import HostClient
import KoreUI
import LinkProtocol
import src

final class DriveBoxLocalCopy: Storyline {
    override class var tags: Set<Tag> { [.drive] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let spec = DriveBoxSpec(
            alias: "drive-local", folder: "/home/me/app",
            chats: [DriveBoxChat(id: "lc1", title: "Plan the trip"), DriveBoxChat(id: "lc2", title: "Old notes")])
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let seams: @MainActor @Sendable (StoryContext) -> LocalCopyRig = { story in story.stash(LocalCopyRig.self) { LocalCopyRig(box(story)) } }
        let local: @MainActor @Sendable (StoryContext) -> Workspace? = { story in
            story.app.workspace.flatMap { $0.isClosed ? nil : $0 }
        }
        let state: @MainActor @Sendable (StoryContext) -> String? = { story in
            let window = local(story)
            return "box window \((try? box(story).workspace()) != nil), local \(window != nil), cue \(window?.storyLocalCue ?? "-"), "
                + "tabs \(window?.tabs.map(\.title) ?? []), flushes \(seams(story).flushes), sent \(seams(story).sent), asked \(box(story).asked.suffix(4))"
        }
        let name = NodeNames.name(spec.alias)
        return [
            Do("This storyline's folder syncs with the box folder") { story in
                _ = box(story)
                _ = story.stash(DrivePairReset.self) { DrivePairReset(alias: spec.alias, folder: spec.folder) }
                SyncPairList.shared.pair(mac: driveRealFolder(story.folder), alias: spec.alias, box: spec.folder)
                _ = seams(story)
            },
            BoxStep("Open the box folder's window with its two chats, linked") { try await box($0).open($0) },
            Expect("both chats are tabs", found: state) { story in (try? box(story).workspace().tabs.map(\.title)) == ["Plan the trip", "Old notes"] },
            Do("Note where the window is, then the box goes away") { story in
                let scripted = box(story)
                seams(story).frame = try scripted.workspace().window?.frame
                scripted.connection.backoff = [.seconds(600)]
                scripted.connection.stableAfter = .seconds(1)
                scripted.down = true
                scripted.connection.relink("drive: the box went away")
            },
            WaitForElement(.id(StoryID.Boxes.offlineLocal), timeout: .seconds(20)),
            Press(.id(StoryID.Boxes.offlineLocal)),
            Expect("the same place is now this Mac's window on the local copy, the box's chats in it, dim", timeout: .seconds(15), found: state) { story in
                guard let window = local(story), let copy = window.storyLocalCopy, (try? box(story).workspace()) == nil else { return false }
                return copy.chats == ["lc1", "lc2"] && window.storyAway == ["Plan the trip": false, "Old notes": false]
                    && window.window?.frame == seams(story).frame && window.storyLocalCue == "\(name) can't be reached · local copy"
            },
            Do("Close the box's “Old notes” here") { story in
                guard let window = local(story), let tab = window.tabs.first(where: { $0.title == "Old notes" }) else {
                    throw StoryFailure.modelMissing("the “Old notes” tab")
                }
                window.storyClose(tab)
            },
            Expect("it's noted as closed", found: state) { story in local(story)?.storyLocalCopy?.closed == ["lc2"] },
            Do("Edit a file in the local folder") { story in
                try Data("edited while the box was away\n".utf8).write(to: story.folder.appendingPathComponent("notes.txt"))
            },
            StartChat(),
            Send("hello from the local copy"),
            TurnFinished(),
            Expect("a new chat here, with its session", found: state) { story in story.app.chat?.sessionId != nil },
            Do("The box is back, and the link dials it") { story in
                box(story).down = false
                box(story).connection.retry()
            },
            Expect("the window says so and waits", timeout: .seconds(15), found: state) { story in
                local(story)?.storyLocalCue == "\(name) is back · Resync" && (try? box(story).workspace()) == nil
            },
            Press(.id(StoryID.Boxes.resync)),
            Expect("one last sync, the new chat moved, the chat closed here left as it was there, the box window back in the same place", timeout: .seconds(20), found: state) {
                story in
                guard let window = try? box(story).workspace(), local(story) == nil else { return false }
                let rig = seams(story)
                return rig.flushes == 1 && rig.sent == [story.variant?.provider ?? "claude"] && !box(story).asked.contains { $0.hasPrefix("chat.close") }
                    && window.tabs.map(\.title).contains("Plan the trip")
                    && window.tabs.map(\.title).contains("hello from the local copy") && window.window?.frame == rig.frame
                    && !Workspace.storyLocalCopyKept(mac: driveRealFolder(story.folder).path)
            },
        ]
    }
}

@MainActor
final class LocalCopyRig: StoryFinishing {
    var flushes = 0
    var sent: [String] = []
    var frame: NSRect?
    private var restore: (@MainActor () -> Void)?

    init(_ box: ScriptedDriveBox) {
        restore = Workspace.storyLocalCopyRig(
            alias: box.alias, flushed: { [weak self] in self?.flushes += 1 },
            sent: { [weak self, weak box] chat in
                self?.sent.append(chat.provider.id)
                let id = "moved-\(self?.sent.count ?? 0)"
                box?.adopt(DriveBoxChat(id: id, title: chat.title))
                return id
            })
    }

    func finish() { restore?() }
}
