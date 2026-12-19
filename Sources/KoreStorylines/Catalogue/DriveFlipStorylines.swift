import AppKit
import Foundation
import HostClient
import KoreUI
import LinkProtocol
import src

final class DriveBoxFlip: Storyline {
    override class var tags: Set<Tag> { [.drive] }
    override class var variants: [Variant] { [.claude, .codex] }

    override func steps() -> [any Step] {
        let spec = DriveBoxSpec(
            alias: "drive-flip", folder: "/home/me/app", caps: [WindowSide.cap, "move"],
            chats: [DriveBoxChat(id: "fl1", title: "Fix the bug"), DriveBoxChat(id: "fl2", title: "Plan the trip")])
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let seams: @MainActor @Sendable (StoryContext) -> FlipRig = { story in story.stash(FlipRig.self) { FlipRig(box(story), root: story.folder.deletingLastPathComponent()) } }
        let local: @MainActor @Sendable (StoryContext) -> Workspace? = { story in
            story.app.workspace.flatMap { $0.isClosed || $0.storyOnBox ? nil : $0 }
        }
        let state: @MainActor @Sendable (StoryContext) -> String? = { story in
            let rig = seams(story)
            return "box window \((try? box(story).workspace()) != nil), local \(local(story)?.tabs.map(\.title) ?? []), flushes \(rig.flushes), "
                + "brought \(rig.brought), sent \(rig.sent), resumed here \(rig.resumedHere), there \(rig.resumedThere), line \(Workspace.storyFlipLine(mac: driveRealFolder(story.folder)))"
        }
        let mac: @MainActor @Sendable (StoryContext) -> URL = { driveRealFolder($0.folder) }
        return [
            Do("This storyline's folder syncs with the box folder") { story in
                _ = box(story)
                _ = story.stash(DrivePairReset.self) { DrivePairReset(alias: spec.alias, folder: spec.folder) }
                SyncPairList.shared.pair(mac: mac(story), alias: spec.alias, box: spec.folder)
                seams(story).working = ["Fix the bug"]
            },
            BoxStep("Open the box folder's window with its two chats, one mid-answer") { try await box($0).open($0) },
            Expect("both chats are tabs on the box", found: state) { story in (try? box(story).workspace().tabs.map(\.title)) == ["Fix the bug", "Plan the trip"] },
            WaitForElement(.id(StoryID.Boxes.toLocal)),
            Press(.id(StoryID.Boxes.toLocal)),
            Expect("one flip: everything stopped, copied and synced, both chats here in their order, the one mid-answer carries on here", timeout: .seconds(20), found: state) { story in
                guard let window = local(story), (try? box(story).workspace()) == nil else { return false }
                let rig = seams(story)
                let titles = window.tabs.map(\.title)
                return rig.flushes == 1 && rig.brought == ["fl1", "fl2"] && titles.firstIndex(of: "Fix the bug").map { at in titles.dropFirst(at + 1).contains("Plan the trip") } == true
                    && rig.resumedHere.map(\.title) == ["Fix the bug"] && !Workspace.storyFlipPending(mac: mac(story))
            },
            Expect("the CLI here was asked to carry on", timeout: .seconds(10), found: state) { story in
                guard let session = seams(story).resumedHere.first?.session else { return false }
                return ScriptedWorld.shared.backend(session: session)?.log.contains(.send("Continue")) == true
            },
            Do("Now “Plan the trip” is working here, and a moment passes") { story in
                seams(story).working = ["Plan the trip"]
                seams(story).later?()
            },
            WaitForElement(.id(StoryID.Boxes.toBox)),
            Press(.id(StoryID.Boxes.toBox)),
            Expect("one flip back: synced, both chats on the box again as the same chats, the one mid-answer carries on there", timeout: .seconds(20), found: state) { story in
                guard let window = try? box(story).workspace(), local(story) == nil else { return false }
                let rig = seams(story)
                return rig.flushes == 2 && rig.sent == ["Fix the bug", "Plan the trip"] && rig.resumedThere == ["fl2"]
                    && Set(window.tabs.map(\.title)).isSuperset(of: ["Fix the bug", "Plan the trip"]) && !Workspace.storyFlipPending(mac: mac(story))
            },
            Do("Close the box window the flip opened") { story in (try? box(story).workspace())?.window?.close() },
        ]
    }
}

@MainActor
final class FlipRig: StoryFinishing {
    var working: Set<String> = []
    var flushes = 0
    var brought: [String] = []
    var sent: [String] = []
    var resumedHere: [(title: String, session: String)] = []
    var resumedThere: [String] = []
    var later: (@MainActor () -> Void)?
    private var restore: (@MainActor () -> Void)?

    init(_ box: ScriptedDriveBox, root: URL) {
        let hosts = root.appendingPathComponent("flip-hosts-\(UUID().uuidString.prefix(6))")
        let installed = Workspace.storyFlipRig(
            root: hosts,
            working: { [weak self] in self?.working.contains($0) == true },
            flushed: { [weak self] in self?.flushes += 1 },
            brought: { [weak self] id in self?.brought.append(id) },
            sent: { [weak self, weak box] title, was in
                self?.sent.append(title)
                if let was { return was }
                let id = "back-\(self?.sent.count ?? 0)"
                box?.adopt(DriveBoxChat(id: id, title: title))
                return id
            },
            resumedHere: { [weak self] title, session in self?.resumedHere.append((title, session)) },
            resumedThere: { [weak self] id in self?.resumedThere.append(id) })
        later = installed.later
        restore = {
            installed.restore()
            try? FileManager.default.removeItem(at: hosts)
        }
    }

    func finish() { restore?() }
}
