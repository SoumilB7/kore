import AppKit
import Foundation
import HostClient
import KoreTrust
import KoreUI
import Tailnet

final class DevicesAddPhone: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        let icon = Locator.id(StoryID.Net.icon)
        return super.steps() + [
            DevicesSetUp(),
            ExpectElement(icon),
            Self.icon("KoreNet is off", dimmed: true),
            Press(icon),
            WaitForElement(.id(StoryID.Net.panel)),
            Expect("the popup says KoreNet is off") { _ in Devices.shared.picture().net == .off },
            ExpectElement(.id(StoryID.Net.tailnet)),
            Expect("Kore's tailnet: off") { _ in DevicesWords.tailnetSetting(Devices.shared.picture()) == OwnCue("off", nil) },
            Press(.id(StoryID.Net.add)),
            WaitForElement(.id(StoryID.Options.panel)),
            Expect("the +'s two rows, both open with KoreNet off") { _ in
                StoryID.Options.rows.map(\.title) == ["Add a box", "Add a phone"] && StoryID.Options.rows.allSatisfy(\.enabled)
            },
            WaitIdle(), Snapshot("devices-plus-menu"),
            Press(.id(StoryID.Options.item(1))),
            Expect("Add a phone turned KoreNet on") { _ in Devices.shared.picture().net == .running },
            WaitForElement(.id(StoryID.Net.countdown)),
            Expect("the Add device window open, the icon's dot accent") { _ in
                Devices.shared.picture().addOpen(at: Date()) && Devices.shared.look().dot == .accent
            },
            ExpectElement(.id(StoryID.Net.phoneApp)),
            ExpectElement(.id(StoryID.Net.searching)),
            Do("the joined line stays until Done") { _ in DevicesStory.phones?.joinedFor = 120 },
            Snapshot("devices-adding"),
            Press(.id(StoryID.Net.phoneApp)),
            Expect("the release page asked for") { _ in DevicesStory.opened.last == Devices.phoneAppURL },
            Do("Pixel 9 chooses Join KoreNet") { _ in DevicesStory.phones?.knock(name: "Pixel 9") },
            WaitForElement(.id(StoryID.Net.card)),
            Expect("Allow waits a second") { _ in DeviceCardPanel.isOpen && !DeviceCardPanel.armed },
            Press(.id(StoryID.Net.allow)),
            Expect("an early press does nothing") { _ in DeviceCardPanel.isOpen && DevicesStory.phones?.phones.isEmpty == true },
            Expect("Allow armed", timeout: .seconds(3)) { _ in DeviceCardPanel.armed },
            Snapshot("devices-allow-card"),
            Press(.id(StoryID.Net.allow)),
            Expect("the card gone, Pixel 9 allowed") { _ in !DeviceCardPanel.isOpen && DevicesStory.phones?.log.contains("allow Pixel 9") == true },
            WaitForElement(Self.row("Pixel 9")),
            Expect("Pixel 9 connected in Devices") { _ in
                Devices.shared.picture().devices.contains { $0.name == "Pixel 9" && $0.kind == .phone && $0.status == .connected }
            },
            WaitForElement(.id(StoryID.Net.joined)),
            ExpectElement(.id(StoryID.Net.searching), .absent),
            ExpectElement(.id(StoryID.Net.phoneApp), .absent),
            Self.icon("Pixel 9 joined", dimmed: false),
            WaitIdle(), Snapshot("devices-phone-joined"),
            Press(.id(StoryID.Net.joinedDone)),
            Expect("Done ended the window") { _ in !Devices.shared.picture().addOpen(at: Date()) },
            ExpectElement(.id(StoryID.Net.joined), .absent),
            ExpectElement(.id(StoryID.Net.countdown), .absent),
            DevicesPlus("Add a phone"),
            WaitForElement(.id(StoryID.Net.searching)),
            Expect("searching again, nothing joined") { _ in Devices.shared.picture().addOpen(at: Date()) && Devices.shared.picture().joined == nil },
            Do("Pixel 8 chooses Join KoreNet") { _ in DevicesStory.phones?.knock(name: "Pixel 8") },
            WaitForElement(.id(StoryID.Net.card)),
            Press(.id(StoryID.Net.deny)),
            Expect("denied, nothing added") { _ in
                !DeviceCardPanel.isOpen && DevicesStory.phones?.log.contains("deny Pixel 8") == true && DevicesStory.phones?.phones.count == 1
            },
            Do("Pixel 7 knocks, then gives up") { _ in
                DevicesStory.phones?.knock(name: "Pixel 7")
                DevicesStory.phones?.giveUp()
            },
            WaitForElement(.id(StoryID.Net.cardClose)),
            Expect("stopped waiting") { _ in DeviceCardPanel.stopped },
            Press(.id(StoryID.Net.cardClose)),
            Expect("the card closed") { _ in !DeviceCardPanel.isOpen },
            Press(.id(StoryID.Net.closeAdd)),
            Expect("the window over, the icon quiet") { _ in
                !Devices.shared.picture().addOpen(at: Date()) && Devices.shared.look() == NetIconLook(dimmed: false, dot: nil, line: "\(DevicesStory.mac) and Pixel 9 connected · using Tailscale")
            },
            ExpectElement(.id(StoryID.Net.countdown), .absent),
            Press(.id(StoryID.Net.toggle)),
            Self.icon("KoreNet is off", dimmed: true),
            Press(icon),
            ExpectElement(.id(StoryID.Net.panel), .absent),
        ]
    }

    static func icon(_ line: String, dimmed: Bool) -> Expect {
        Expect("the icon: “\(line)”", found: { _ in "\(Devices.shared.look())" }) { _ in
            let look = Devices.shared.look()
            return look.line == line && look.dimmed == dimmed
        }
    }

    static func row(_ name: String) -> Locator {
        Locator("\(name)'s row") { _ in
            guard let row = Devices.shared.picture().devices.first(where: { $0.name == name }) else { return .failure(LocatorMiss("no \(name)", pending: true)) }
            return .success(StoryID.Net.row(row.id))
        }
    }
}

final class DevicesTakeOffline: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        let phone = DevicesAddPhone.row("Pixel 9")
        return super.steps() + [
            DevicesSetUp(on: true, phone: "Pixel 9", box: "mybox"),
            Press(.id(StoryID.Net.icon)),
            WaitForElement(.id(StoryID.Net.panel)),
            WaitForElement(phone),
            ExpectElement(.id(StoryID.Net.tailnet)),
            ExpectElement(.id(StoryID.Net.keepBoxes)),
            WaitIdle(), Snapshot("devices-pane"),
            Press(Self.more("Pixel 9")),
            WaitForElement(.id(StoryID.Options.panel)),
            Press(.id(StoryID.Options.item(1))),
            Expect("Pixel 9 taken offline") { _ in Self.detail("Pixel 9") == "taken offline" && DevicesStory.phones?.log.last == "offline" },
            Snapshot("devices-taken-offline"),
            Press(Self.part("Pixel 9", .reload)),
            Expect("Pixel 9 back") { _ in Self.detail("Pixel 9") == nil && DevicesStory.phones?.log.last == "online" },
            Press(Self.more("Pixel 9")), DriveMenuPick("Take offline"),
            Expect("⋯ Take offline: Pixel 9 offline") { _ in Self.detail("Pixel 9") == "taken offline" && DevicesStory.phones?.log.last == "offline" },
            Press(Self.more("Pixel 9")), DriveMenuPick("Bring online"),
            Expect("⋯ Bring online: Pixel 9 back") { _ in Self.detail("Pixel 9") == nil && DevicesStory.phones?.log.last == "online" },
            Press(Self.more("Pixel 9")), DriveMenuPick("Get logs"),
            Expect("⋯ Get logs: its log asked for", found: { _ in DevicesStory.phones?.log.last }) { _ in DevicesStory.phones?.log.last == "logs" },
            Press(Self.part("mybox", .stop)),
            Expect("mybox taken offline") { _ in NetPauses.shared.contains("mybox") && Self.detail("mybox") == "taken offline" },
            Expect("never dialled while it is") { _ in HostConnection.isPaused("mybox") },
            Expect("the icon stays quiet for it") { _ in Devices.shared.look().dot == nil },
            Press(Self.part("mybox", .reload)),
            Expect("mybox back") { _ in !NetPauses.shared.contains("mybox") && Self.detail("mybox") == "Tailscale" },
        ]
    }

    static func more(_ name: String) -> Locator {
        Locator("\(name)'s ⋯") { _ in
            guard let row = Devices.shared.picture().devices.first(where: { $0.name == name }) else { return .failure(LocatorMiss("no \(name)", pending: true)) }
            return .success(StoryID.Net.more(row.id))
        }
    }

    static func detail(_ name: String) -> String? {
        Devices.shared.picture().devices.first { $0.name == name }.flatMap { DevicesWords.detail($0, now: Date()) }
    }

    static func part(_ name: String, _ part: StoryID.Part) -> Locator {
        Locator("\(name)'s \(part)") { _ in
            guard let row = Devices.shared.picture().devices.first(where: { $0.name == name }) else { return .failure(LocatorMiss("no \(name)", pending: true)) }
            return .success(StoryID.Net.row(row.id).part(part))
        }
    }
}

final class DevicesJoinKoreNet: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        let sheet = Locator.id(StoryID.Net.sheet)
        return super.steps() + [
            DevicesSetUp(on: true, box: "mybox", ssh: true),
            Press(.id(StoryID.Net.icon)),
            WaitForElement(.id(StoryID.Net.panel)),
            Expect("mybox runs via SSH and can join") { _ in
                Devices.shared.picture().devices.first { $0.id == "mybox" }.map { $0.canJoin && DevicesWords.detail($0, now: Date()) == "SSH (mybox)" } == true
            },
            Press(DevicesTakeOffline.part("mybox", .use)),
            WaitForElement(sheet),
            ExpectElement(.id(StoryID.Net.panel)),
            Self.rows(["✓ kore-host 0.31 · over SSH", "… Tailscale on mybox…"]),
            Do("mybox says its Tailscale runs") { _ in Self.advance() },
            Self.rows(["✓ kore-host 0.31 · over SSH", "✓ Tailscale on mybox · running", "… Reaching mybox on the tailnet…", "– Allowed by SSH"]),
            Snapshot("devices-join-reaching"),
            Do("on the tailnet, allowed by SSH") { _ in Self.advance() },
            Expect("done: SSH still works too") { _ in Devices.shared.joining?.ending == .done },
            ExpectElement(sheet, .absent, timeout: .seconds(4)),
            Do("join again; mybox's Tailscale is down") { story in
                DevicesStory.join.path = .noSudo
                Devices.shared.openJoin("mybox", in: story.window)
            },
            WaitForElement(sheet),
            Do("the box says so") { _ in Self.advance() },
            Self.rows(["✓ kore-host 0.31 · over SSH", "● Tailscale on mybox is stopped"]),
            ExpectElement(.id(StoryID.Net.sheetButton("copy-sudo"))),
            Snapshot("devices-join-no-sudo"),
            Press(.id(StoryID.Net.sheetButton("use-kore's-tailnet"))),
            Self.rows(["✓ kore-host 0.31 · over SSH", "✓ Kore's tailnet on mybox · no root", "● Sign in for mybox"]),
            Press(.id(StoryID.Net.sheetButton("sign-in"))),
            Expect("signed in: reaching the tailnet") { _ in DevicesStory.join.log.suffix(2) == ["kore tailnet", "sign in"] },
            Do("on the tailnet, allowed by SSH") { _ in Self.advance() },
            ExpectElement(sheet, .absent, timeout: .seconds(4)),
            Do("join again; the box's egress is locked down") { story in
                DevicesStory.join.path = .unreachable
                Devices.shared.openJoin("mybox", in: story.window)
                Self.advance()
                Self.advance()
            },
            Expect("it stays on SSH") { _ in Devices.shared.joining?.ending == .unreachable && BoxNetJoin.unreachable.contains("mybox") },
            Press(.id(StoryID.Net.sheetButton("close"))),
            ExpectElement(sheet, .absent),
        ]
    }

    static func advance() {
        guard let join = Devices.shared.joining else { return }
        DevicesStory.join.advance(join)
    }

    static func rows(_ expected: [String]) -> Expect {
        Expect("the sheet: \(expected.joined(separator: " / "))", found: { _ in Self.now().joined(separator: " / ") }) { _ in Self.now() == expected }
    }

    static func now() -> [String] {
        (Devices.shared.joining?.rows ?? []).map { row in
            let mark = switch row.mark {
            case .done: "✓"
            case .working: "…"
            case .attention: "●"
            case .skipped: "–"
            }
            return "\(mark) \(row.title)" + (row.detail.map { " · " + $0 } ?? "")
        }
    }
}

final class DevicesFromWelcome: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            DevicesSetUp(on: true, phone: "Pixel 9"),
            ShowWelcome(),
            Expect("the Welcome has the network icon, no box button", found: { _ in
                let icons = StoryRegistry.ids.filter { $0.hasPrefix("net.") || $0.hasPrefix("titlebar.") }
                let windows = NSApp.windows.filter(\.isVisible).map { "\($0.title)" + ($0 === Self.welcome ? "*" : "") }
                return "ids \(icons) windows \(windows) in-welcome \(Self.welcome.map { StoryRegistry.entries(StoryID.Net.icon.raw, in: $0).count } ?? -1)"
            }) { _ in
                Self.welcome.map { StoryRegistry.entry(StoryID.Net.icon.raw, in: $0) != nil } == true
                    && !StoryRegistry.ids.contains("titlebar.boxes")
            },
            Do("Press the Welcome's network icon") { _ in Self.press() },
            Expect("the Devices popup in the Welcome, under its icon") { _ in Self.welcome.map(DevicesPopupPlace.showsUnderIcon(in:)) == true },
            Expect("Pixel 9 listed") { _ in Devices.shared.picture().devices.contains { $0.name == "Pixel 9" } },
            Snapshot("devices-from-welcome"),
            Do("Press it again") { _ in Self.press() },
            Expect("closed") { _ in !Devices.shared.popupOpen },
        ]
    }

    static var welcome: NSWindow? { NSApp.windows.first { $0.title == ListKeys.welcome && $0.isVisible } }

    static func press() {
        guard let welcome else { return }
        StoryRegistry.entry(StoryID.Net.icon.raw, in: welcome)?.press?()
    }
}

final class DevicesAddBox: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            DevicesSetUp(scriptedBoxes: true, release: true),
            Press(.id(StoryID.Net.icon)),
            WaitForElement(.id(StoryID.Net.panel)),
            Expect("KoreNet off, no rows yet") { _ in Devices.shared.picture().net == .off && Devices.shared.picture().devices.isEmpty },
            ExpectElement(.id(StoryID.Net.add)),
            ExpectElement(.id(StoryID.Net.useSSH), .absent),
            Snapshot("devices-add-box-1-row"),
            DevicesPlus("Add a box"),
            WaitForElement(.id(StoryID.Net.useSSH)),
            WaitForElement(.id(StoryID.Net.newBox)),
            Expect("asked the release once, no tailnet boxes") { _ in
                DevicesStory.releaseAsks == 1 && !StoryRegistry.ids.contains { $0.contains("net.add.peer") }
            },
            Snapshot("devices-add-box-2-choices"),
            Press(.id(StoryID.Net.add)),
            ExpectElement(.id(StoryID.Net.useSSH), .absent),
            ExpectElement(.id(StoryID.Options.panel), .absent),
            DevicesPlus("Add a box"),
            WaitForElement(.id(StoryID.Net.useSSH)),
            Press(.id(StoryID.Net.useSSH)),
            WaitForElement(.id(StoryID.Net.boxField)),
            ExpectElement(.id(StoryID.Net.boxHost("gpu-box"))),
            Expect("the field has the keys") { story in (story.window?.firstResponder as? NSTextView)?.isFieldEditor == true },
            TypeText("myb"),
            ExpectElement(.id(StoryID.Net.boxHost("gpu-box")), .absent),
            ExpectElement(.id(StoryID.Net.boxHost("mybox"))),
            Snapshot("devices-add-box-3-alias"),
            TypeText("ox\n"),
            WaitForElement(.id(StoryID.Net.boxLine)),
            ExpectElement(.id(StoryID.Net.boxField), .absent),
            Expect("mybox listed: its row in Devices") { _ in
                DevicesStory.boxes?.log == ["add mybox"] && Devices.shared.picture().devices.contains { $0.id == "mybox" && $0.kind == .box }
            },
            Do("mybox answers over SSH: no kore-host there") { _ in DevicesStory.boxes?.answer("mybox") },
            WaitForElement(.id(StoryID.Net.boxLineAction)),
            Expect("its line: not set up · Set up") { _ in Self.line() == "Not set up on mybox · Set up" },
            Snapshot("devices-add-box-4-not-set-up"),
            Press(.id(StoryID.Net.boxLineAction)),
            Expect("set up under way") { _ in DevicesStory.boxes?.log.last == "Set up mybox" && Self.line() == "Checking mybox…" },
            Do("two steps on") { _ in
                DevicesStory.boxes?.advance("mybox")
                DevicesStory.boxes?.advance("mybox")
            },
            Expect("the first build, with its quiet hint") { _ in Self.line() == BoxHostBuild.stepLine("Building kore-host for Linux x86_64", hint: BoxHostBuild.firstBuildHint) },
            Snapshot("devices-add-box-5-building"),
            Do("to the end") { _ in
                DevicesStory.boxes?.advance("mybox")
                DevicesStory.boxes?.advance("mybox")
            },
            Expect("Ready, and connected in Devices") { _ in
                Self.line() == "Ready" && Devices.shared.picture().devices.first { $0.id == "mybox" }?.status == .connected
            },
            Snapshot("devices-add-box-6-ready"),
        ]
    }

    static func line() -> String? {
        DevicesStory.boxes?.note("mybox").map { note in note.line + (note.action.map { " · " + $0.title } ?? "") }
    }
}

final class DevicesAddBoxOnTailnet: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            DevicesSetUp(on: true, scriptedBoxes: true, release: false, peers: ["box-2"]),
            Press(.id(StoryID.Net.icon)),
            WaitForElement(.id(StoryID.Net.panel)),
            DevicesPlus("Add a box"),
            WaitForElement(.id(StoryID.Net.welcomePeer("box-2"))),
            ExpectElement(.id(StoryID.Net.useSSH)),
            ExpectElement(.id(StoryID.Net.newBox), .absent),
            Snapshot("devices-add-box-tailnet"),
            Press(.id(StoryID.Net.welcomePeer("box-2"))),
            WaitForElement(.id(StoryID.Net.card)),
            Expect("Allow armed", timeout: .seconds(3)) { _ in DeviceCardPanel.armed },
            ExpectElement(.id(StoryID.Net.claimCode)),
            Do("type the claim code") { _ in DeviceCardPanel.type(ScriptedClaims.code) },
            Press(.id(StoryID.Net.allow)),
            Expect("box-2 claimed and listed") { _ in
                DevicesStory.claims?.allowed == ["box-2"] && DevicesStory.boxes?.log == ["add box-2"]
            },
        ]
    }
}

final class DevicesPane: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        let icon = Locator.id(StoryID.Net.icon)
        let pane = Locator.id(StoryID.Net.panel)
        let explorer = Locator.id(StoryID.Explorer.sash)
        return super.steps() + [
            DevicesSetUp(on: true, box: "mybox", pending: "Pixel 9"),
            Do("open the explorer") { story in try Self.workspace(story).explorerOpen = true },
            WaitForElement(explorer),
            Press(icon),
            WaitForElement(pane),
            WaitForElement(.id(StoryID.Net.sash)),
            ExpectElement(explorer, .absent),
            Expect("open in the explorer's place", found: { story in "\(Self.facts(story))" }) { story in
                let workspace = try Self.workspace(story)
                return workspace.devicesOpen && !workspace.explorerOpen
            },
            Expect("the pane is on the window's leading side, 290 wide") { story in
                guard let frame = StoryElement(StoryID.Net.panel)?.frame, let window = story.window?.contentView?.bounds else { return false }
                return abs(frame.width - 290) < 1 && abs(frame.minX - window.minX) < 1
            },
            Snapshot("devices-pane"),
            Do("open the explorer") { story in try Self.workspace(story).explorerOpen = true },
            ExpectElement(pane, .absent),
            Expect("the explorer back, Devices closed") { story in
                let workspace = try Self.workspace(story)
                return !workspace.devicesOpen && workspace.explorerOpen
            },
            Press(icon),
            WaitForElement(pane),
            Press(icon),
            ExpectElement(pane, .absent),
            Expect("closed, neither pane open") { story in
                let workspace = try Self.workspace(story)
                return !workspace.devicesOpen && !workspace.explorerOpen
            },
            Press(icon),
            WaitForElement(pane),
            Drag(.id(StoryID.Net.sash), by: CGVector(dx: 50, dy: 0)),
            Expect("widened to 340 by its sash", found: { story in "\(Self.facts(story))" }) { story in
                guard let frame = StoryElement(StoryID.Net.panel)?.frame else { return false }
                return try abs(Self.workspace(story).devicesWidth - 340) < 1 && abs(frame.width - 340) < 1
            },
            Relaunch(),
            WaitForElement(pane),
            Expect("open again at 340", found: { story in "\(Self.facts(story))" }) { story in
                let workspace = try Self.workspace(story)
                return workspace.devicesOpen && abs(workspace.devicesWidth - 340) < 1 && !workspace.explorerOpen
            },
            WaitForElement(.id(StoryID.Net.pending(Self.pendingKey))),
            Press(.id(StoryID.Net.pending(Self.pendingKey))),
            WaitForElement(.id(StoryID.Net.card)),
            ExpectElement(pane),
            Expect("the card asks about Pixel 9") { _ in DeviceCardPanel.isOpen && DevicesStory.phones?.log.last == "ask Pixel 9" },
            Press(.id(StoryID.Net.deny)),
            Expect("the card gone, the pane still open") { story in try !DeviceCardPanel.isOpen && Self.workspace(story).devicesOpen },
            SizeWindow(width: 600),
            WaitForElement(pane),
            Expect("floating at the leading edge", found: { story in "\(Self.facts(story))" }) { story in
                guard let frame = StoryElement(StoryID.Net.panel)?.frame, let window = story.window?.contentView?.bounds else { return false }
                return try Self.workspace(story).hasOverlay && abs(frame.minX - window.minX) < 1
            },
            Snapshot("devices-pane-floating"),
            Key(.escape),
            ExpectElement(pane, .absent),
            Expect("closed by Esc") { story in try !Self.workspace(story).devicesOpen },
            RestoreWindow(),
        ]
    }

    static let pendingKey = "nodekey:pixel-9"

    static func workspace(_ story: StoryContext) throws -> Workspace {
        guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
        return workspace
    }

    static func facts(_ story: StoryContext) -> String {
        guard let workspace = story.app.workspace else { return "no workspace" }
        let pane = StoryElement(StoryID.Net.panel)?.frame.map { "\($0)" } ?? "none"
        return "devices \(workspace.devicesOpen) at \(workspace.devicesWidth) (\(pane)), explorer \(workspace.explorerOpen) at \(StoryElement(StoryID.Explorer.sash)?.frame?.minX ?? -1)"
    }
}

@MainActor
enum DevicesStory {
    static var phones: ScriptedPhones?
    static var net: ScriptedNet?
    static var join = ScriptedJoin()
    static var opened: [URL] = []
    static var mac: String { "MacBook" }
    static var openURL: (@MainActor (URL) -> Void)?
    static var openApp: (@MainActor () -> Void)?
    static var joinRunner: (@MainActor (String) -> (any BoxNetJoinRunner)?)?
    static var boxes: ScriptedBoxes?
    static var claims: ScriptedClaims?
    static var releaseAsks = 0
    static var claimsBefore: (any BoxClaims)?
}

struct DevicesSetUp: Step {
    var on = false
    var phone: String?
    var box: String?
    var ssh = false
    var scriptedBoxes = false
    var release: Bool?
    var peers: [String] = []
    var pending: String?
    var label: String { "KoreNet scripted: " + (on ? "on" : "off") + (phone.map { ", " + $0 } ?? "") + (box.map { ", " + $0 } ?? "") + (scriptedBoxes ? ", box list" : "") }

    func run(_ story: StoryContext) async throws {
        let net = ScriptedNet()
        if on { net.set(true) }
        let phones = ScriptedPhones()
        if let phone { phones.phones = [PhoneFacts(id: UUID(), name: phone, connected: true, presence: nil, lastSeen: Date())] }
        DevicesStory.net = net
        DevicesStory.phones = phones
        DevicesStory.join = ScriptedJoin()
        DevicesStory.opened = []
        let devices = Devices.shared
        if DevicesStory.openURL == nil {
            DevicesStory.openURL = devices.openURL
            DevicesStory.openApp = devices.openTailscaleApp
            DevicesStory.joinRunner = devices.joinRunner
            DevicesStory.claimsBefore = devices.claims
        }
        devices.net = net
        devices.phones = phones
        devices.macNameOverride = DevicesStory.mac
        devices.openURL = { DevicesStory.opened.append($0) }
        devices.openTailscaleApp = { DevicesStory.opened.append(URL(string: "app:tailscale")!) }
        devices.joinRunner = { _ in DevicesStory.join }
        if let box {
            let ssh = self.ssh
            let waiting = pending.map { name in
                PendingDevice(
                    nodeKey: "nodekey:" + name.lowercased().replacingOccurrences(of: " ", with: "-"), device: UUID(), name: name, kind: .phone,
                    identityKey: Data([2]), userId: 7, tags: [], fqdn: name.lowercased() + ".ts.net.", login: "you@example.com", at: Date())
            }
            devices.boxes = {
                var facts = BoxFacts(key: box, name: box)
                facts.listed = .ready
                facts.online = true
                facts.route = ssh ? .ssh(alias: box, grant: "mac") : .net
                if !ssh { facts.entry = NodeDirectory.Entry(device: UUID(), name: box, ssh: box, nodeKey: "nodekey:" + box, identityKey: Data([1]), enrolled: true) }
                facts.pending = waiting.map { [$0] } ?? []
                facts.paused = NetPauses.shared.contains(box)
                if facts.paused { facts.online = false }
                return [facts]
            }
        } else {
            devices.boxes = { [] }
        }
        DevicesStory.boxes = nil
        if scriptedBoxes {
            let boxes = ScriptedBoxes()
            DevicesStory.boxes = boxes
            devices.adder = boxes
            devices.boxes = { boxes.facts() }
        }
        let claims = ScriptedClaims()
        claims.listed = peers.map { ClaimPeer(name: $0, address: "100.64.0.9", nodeKey: "nodekey:" + $0, login: "you@example.com") }
        DevicesStory.claims = claims
        devices.claims = claims
        DevicesStory.releaseAsks = 0
        HostRelease.shared.forget()
        let answer = release
        HostRelease.shared.fetch = {
            await MainActor.run { DevicesStory.releaseAsks += 1 }
            guard let answer else { return nil }
            let assets = answer ? #"[{"name":"kore-host.sh"}]"# : "[]"
            return (200, Data(#"{"tag_name":"v0.2.3","assets":\#(assets)}"#.utf8))
        }
        devices.changed()
        _ = story.stash(DevicesReset.self) { DevicesReset() }
    }
}

private final class DevicesReset: StoryFinishing {
    func finish() {
        let devices = Devices.shared
        devices.endJoin()
        DeviceCardPanel.close()
        devices.net = nil
        devices.phones = nil
        devices.boxes = nil
        devices.macNameOverride = nil
        devices.adderOverride = nil
        devices.claims = DevicesStory.claimsBefore
        HostRelease.shared.forget()
        HostRelease.shared.fetch = HostRelease().fetch
        DevicesStory.boxes = nil
        DevicesStory.claims = nil
        if let openURL = DevicesStory.openURL { devices.openURL = openURL }
        if let openApp = DevicesStory.openApp { devices.openTailscaleApp = openApp }
        if let joinRunner = DevicesStory.joinRunner { devices.joinRunner = joinRunner }
        for key in NetPauses.shared.keys { NetPauses.shared.set(key, paused: false) }
        BoxNetJoin.unreachable = []
        DevicesStory.phones = nil
        DevicesStory.net = nil
    }
}

struct DevicesPlus: Step {
    let row: String
    var label: String { "+ ▸ \(row)" }
    init(_ row: String) { self.row = row }

    func run(_ story: StoryContext) async throws {
        try await Press(.id(StoryID.Net.add)).run(story)
        try await WaitForElement(.id(StoryID.Options.panel)).run(story)
        guard let index = StoryMenus.open.firstIndex(of: row) else {
            throw StoryFailure.expectation("“\(row)” under the + (it has \(StoryMenus.open))")
        }
        try await Press(.id(StoryID.Options.item(index))).run(story)
    }
}

final class DevicesPhoneJoinedClosesItself: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            DevicesSetUp(on: true),
            Do("a short moment") { _ in DevicesStory.phones?.joinedFor = 1.5 },
            Press(.id(StoryID.Net.icon)),
            WaitForElement(.id(StoryID.Net.panel)),
            DevicesPlus("Add a phone"),
            WaitForElement(.id(StoryID.Net.searching)),
            Do("Pixel 9 chooses Join KoreNet") { _ in DevicesStory.phones?.knock(name: "Pixel 9") },
            WaitForElement(.id(StoryID.Net.card)),
            Expect("Allow armed", timeout: .seconds(3)) { _ in DeviceCardPanel.armed },
            Press(.id(StoryID.Net.allow)),
            WaitForElement(.id(StoryID.Net.joined)),
            ExpectElement(.id(StoryID.Net.searching), .absent),
            Expect("“Pixel 9 joined”") { _ in Devices.shared.picture().joined == "Pixel 9" },
            Expect("the window closed by itself", timeout: .seconds(6)) { _ in !Devices.shared.picture().addOpen(at: Date()) },
            ExpectElement(.id(StoryID.Net.joined), .absent),
            ExpectElement(.id(StoryID.Net.searching), .absent),
            ExpectElement(.id(StoryID.Net.countdown), .absent),
            WaitForElement(Self.row("Pixel 9")),
        ]
    }

    static func row(_ name: String) -> Locator { DevicesAddPhone.row(name) }
}

final class DevicesAddPhoneSignsInFirst: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    override func steps() -> [any Step] {
        super.steps() + [
            DevicesSetUp(),
            Do("Turned on, Kore's own tailnet isn't signed in yet") { _ in
                DevicesStory.net?.onAs = (.sidecar, TailnetStatus(backendState: .needsLogin, selfNode: nil))
            },
            Press(.id(StoryID.Net.icon)),
            WaitForElement(.id(StoryID.Net.panel)),
            DevicesPlus("Add a phone"),
            Expect("KoreNet on and waiting for its sign-in, as after its switch: no window yet") { _ in
                let picture = Devices.shared.picture()
                return DevicesStory.net?.facts.on == true && picture.net == .notJoined && !picture.addOpen(at: Date())
            },
            ExpectElement(.id(StoryID.Net.countdown), .absent),
            WaitIdle(), Snapshot("devices-plus-phone-needs-sign-in"),
            Do("Signed in: Kore's tailnet runs") { _ in DevicesStory.net?.set(state: .sidecar, status: ScriptedNet.running) },
            WaitForElement(.id(StoryID.Net.countdown)),
            Expect("the Add device window opened by itself") { _ in Devices.shared.picture().addOpen(at: Date()) },
            Press(.id(StoryID.Net.closeAdd)),
            ExpectElement(.id(StoryID.Net.countdown), .absent),
        ]
    }
}
