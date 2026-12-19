import AppKit
import Foundation
import HostClient
import KoreUI
import LinkProtocol
import src

class DriveBoxFlipFault: Storyline {
    override class var isFamily: Bool { self == DriveBoxFlipFault.self }
    override class var tags: Set<Tag> { [.drive] }
    override class var variants: [Variant] { [.claude, .codex] }

    static let spec = DriveBoxSpec(
        alias: "drive-flip-fault", folder: "/home/me/app", caps: [WindowSide.cap, "move"],
        chats: [DriveBoxChat(id: "ff1", title: "Fix the bug"), DriveBoxChat(id: "ff2", title: "Plan the trip")])

    class var faults: [String: String] { [:] }
    class func after(_ flip: Flip) -> [any Step] { [] }

    struct Flip: Sendable {
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox
        let rig: @MainActor @Sendable (StoryContext) -> FaultyFlipRig
        let local: @MainActor @Sendable (StoryContext) -> Workspace?
        let mac: @MainActor @Sendable (StoryContext) -> URL
        let state: @MainActor @Sendable (StoryContext) -> String?

        @MainActor func onBox(_ story: StoryContext) -> Bool {
            local(story) == nil && (try? box(story).workspace().tabs.map(\.title)) == ["Fix the bug", "Plan the trip"]
        }

        @MainActor func here(_ story: StoryContext) -> Bool {
            guard let window = local(story), (try? box(story).workspace()) == nil else { return false }
            return Set(window.tabs.map(\.title)).isSuperset(of: ["Fix the bug", "Plan the trip"]) && !Workspace.storyFlipPending(mac: mac(story))
        }

        @MainActor func continues(_ story: StoryContext) -> Int {
            rig(story).resumedHere.reduce(0) { sum, resumed in
                sum + (ScriptedWorld.shared.backend(session: resumed.session)?.log.filter { $0 == .send("Continue") }.count ?? 0)
            }
        }
    }

    override func steps() -> [any Step] {
        let spec = Self.spec
        let box: @MainActor @Sendable (StoryContext) -> ScriptedDriveBox = { driveBox($0, spec) }
        let faults = Self.faults
        let rig: @MainActor @Sendable (StoryContext) -> FaultyFlipRig = { story in
            story.stash(FaultyFlipRig.self) { FaultyFlipRig(box(story), root: story.folder.deletingLastPathComponent(), faults: faults) }
        }
        let local: @MainActor @Sendable (StoryContext) -> Workspace? = { story in
            story.app.workspace.flatMap { $0.isClosed || $0.boxAlias != nil ? nil : $0 }
        }
        let mac: @MainActor @Sendable (StoryContext) -> URL = { driveRealFolder($0.folder) }
        let state: @MainActor @Sendable (StoryContext) -> String? = { story in
            let r = rig(story)
            return "box window \((try? box(story).workspace()) != nil), local \(local(story)?.tabs.map(\.title) ?? []), line \(Workspace.storyFlipLine(mac: mac(story)) ?? "-"), "
                + "pending \(Workspace.storyFlipPending(mac: mac(story))), brought \(r.brought), resumed \(r.resumedHere.map(\.title)), faults left \(r.faults.keys.sorted())"
        }
        let flip = Flip(box: box, rig: rig, local: local, mac: mac, state: state)
        return [
            Do("This storyline's folder syncs with the box folder") { story in
                _ = box(story)
                _ = story.stash(DrivePairReset.self) { DrivePairReset(alias: spec.alias, folder: spec.folder) }
                SyncPairList.shared.pair(mac: mac(story), alias: spec.alias, box: spec.folder)
                rig(story).working = ["Fix the bug"]
            },
            BoxStep("Open the box folder's window with its two chats, one mid-answer") { try await box($0).open($0) },
            Expect("both chats are tabs on the box", found: state) { flip.onBox($0) },
            WaitForElement(.id(StoryID.Boxes.toLocal)),
            Press(.id(StoryID.Boxes.toLocal)),
        ] + Self.after(flip)
    }
}

final class DriveBoxFlipUndoneWhileSyncing: DriveBoxFlipFault {
    static let why = "Still syncing · not switched"
    override class var faults: [String: String] { ["settle": why] }
    override class func after(_ flip: Flip) -> [any Step] {
        [
            Expect("the flip undone: both chats still on the box, nothing brought here, the switch says why", timeout: .seconds(20), found: flip.state) { story in
                flip.onBox(story) && flip.rig(story).brought.isEmpty && !Workspace.storyFlipPending(mac: flip.mac(story))
                    && Workspace.storyFlipLine(mac: flip.mac(story))?.contains(why) == true
            },
            Press(.id(StoryID.Boxes.toLocal)),
            Expect("pressed again once synced, the window flips here", timeout: .seconds(20), found: flip.state) { flip.here($0) },
            Expect("the chat that was mid-answer carries on here once", timeout: .seconds(10), found: flip.state) { flip.continues($0) == 1 },
        ]
    }
}

final class DriveBoxFlipCommitReplyLost: DriveBoxFlipFault {
    override class var faults: [String: String] { ["commit": "The link dropped"] }
    override class func after(_ flip: Flip) -> [any Step] {
        [
            Expect("the box had switched, so the flip finishes here though its answer was lost", timeout: .seconds(20), found: flip.state) { story in
                flip.here(story) && flip.rig(story).brought == ["ff1", "ff2"]
            },
            Expect("the chat that was mid-answer carries on here once", timeout: .seconds(10), found: flip.state) { flip.continues($0) == 1 },
        ]
    }
}

final class DriveBoxFlipCutShortFinishesOnRelaunch: DriveBoxFlipFault {
    override class var faults: [String: String] { ["install Plan the trip": "Kore quit"] }
    override class func after(_ flip: Flip) -> [any Step] {
        [
            Expect("cut short after the first chat: the switch is kept to finish, the line says so", timeout: .seconds(20), found: flip.state) { story in
                Workspace.storyFlipPending(mac: flip.mac(story)) && Workspace.storyFlipLine(mac: flip.mac(story))?.contains("Finishing the switch") == true
                    && flip.rig(story).brought == ["ff1"]
            },
            Do("Kore opens again and finishes what its journal kept") { _ in Workspace.storyRecover() },
            Expect("every chat here, the first not brought twice", timeout: .seconds(20), found: flip.state) { story in
                flip.here(story) && flip.rig(story).brought == ["ff1", "ff2"]
            },
            Expect("the chat that was mid-answer carries on here once", timeout: .seconds(10), found: flip.state) { flip.continues($0) == 1 },
        ]
    }
}

@MainActor
final class FaultyFlipRig: StoryFinishing {
    var working: Set<String> = []
    var faults: [String: String]
    var brought: [String] = []
    var resumedHere: [(title: String, session: String)] = []
    private var restore: (@MainActor () -> Void)?

    init(_ box: ScriptedDriveBox, root: URL, faults: [String: String]) {
        self.faults = faults
        let hosts = root.appendingPathComponent("flip-faults-\(UUID().uuidString.prefix(6))")
        let installed = Workspace.storyFlipRig(
            root: hosts,
            working: { [weak self] in self?.working.contains($0) == true },
            flushed: {},
            brought: { [weak self] id in self?.brought.append(id) },
            sent: { [weak box] title, was in
                if let was { return was }
                let id = "back-\(title.count)"
                box?.adopt(DriveBoxChat(id: id, title: title))
                return id
            },
            resumedHere: { [weak self] title, session in self?.resumedHere.append((title, session)) },
            resumedThere: { _ in },
            fault: { [weak self] point in self?.faults.removeValue(forKey: point) })
        restore = {
            installed.restore()
            try? FileManager.default.removeItem(at: hosts)
        }
    }

    func finish() { restore?() }
}
