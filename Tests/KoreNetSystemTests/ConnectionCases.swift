import Foundation
import HostClient
import KoreHost
import KoreNet
import KoreTrust
import Tailnet
import Testing

@testable import KoreLink
@testable import KoreUI

extension KoreNetSystemTests {
    @MainActor final class Moment {
        var at: Duration?
        var from: Duration
        init(_ clock: VirtualClock) { from = clock.now }
        func start(_ clock: VirtualClock) { from = clock.now }
        func note(_ held: Bool, _ clock: VirtualClock) -> Bool {
            if held, at == nil { at = clock.now - from }
            return held
        }
    }

    @MainActor static func entry(_ w: World, _ box: BoxNode) -> NodeDirectory.Entry? {
        box.device.flatMap { w.mac.directory.all[$0.uuidString.lowercased()] }
    }

    @MainActor static func liveBox(_ w: World, ownSignedIn: Bool = true) async throws -> BoxNode {
        await w.koreNetOn()
        let box = try await w.sshBox("mybox", beside: true, ownSignedIn: ownSignedIn, sshOverTailnet: true)
        await w.onKoreNet(box)
        if ownSignedIn {
            await w.step("Kore's own on mybox signed in beside Tailscale, stopped, its node told to the Mac", .event("standby"), until: {
                box.ownTailnet?.signedIn == true && w.net.node(box.ownIP)?.state == .stopped
                    && entry(w, box)?.knownKeys.contains(box.ownKey) == true
                    && w.mac.book.first { $0.id == box.device }?.nodeKeys.contains(box.ownKey) == true
            }) { w.mac.openWindow(box) }
            w.mac.closeWindow(box)
        }
        if ProcessInfo.processInfo.environment["KNS_DEBUG"] != nil {
            print("DBG own=\(String(describing: box.ownTailnet)) ownState=\(String(describing: w.net.node(box.ownIP)?.state)) known=\(String(describing: entry(w, box)?.knownKeys)) book=\(String(describing: w.mac.book.first { $0.id == box.device }?.nodeKeys)) statusPeers=\(w.mac.switcher.status?.peers.map { "\($0.hostName):\($0.online)" } ?? [])")
        }
        return box
    }

    @MainActor static func slow(_ w: World, _ box: BoxNode, _ moved: Moment, _ name: String) {
        guard (moved.at ?? .seconds(999)) > .seconds(10), ProcessInfo.processInfo.environment["KNS_DEBUG"] != nil else { return }
        print("SLOW \(name)\n  mac: " + w.mac.traced.suffix(40).joined(separator: "\n  mac: "))
        print("  box: " + box.journalLines.suffix(30).joined(separator: "\n  box: "))
    }

    @Test func c07BoxTailscaledStopsWithAWindowOpen() async throws {
        try await play("C7 box tailscaled stops, own on standby, window open (the live failure)") { w in
            let box = try await Self.liveBox(w)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.route == .net && w.mac.link(box)?.isOnline == true }) {
                w.mac.openWindow(box)
            }
            let moved = Moment(w.clock)
            let held = await w.step("tailscaled stopped on mybox", .event("systemctl stop tailscaled"), budget: .seconds(60), until: {
                moved.note(box.onOwn && w.mac.link(box)?.route == .net && w.mac.link(box)?.isOnline == true, w.clock)
            }) {
                moved.start(w.clock)
                box.stopTailscaled()
            }
            print("MOVED C7 \(String(describing: moved.at))")
            Self.slow(w, box, moved, "C7")
            if !held { print("BOXJ " + box.journalLines.suffix(30).joined(separator: "\nBOXJ ")) }
            #expect(held, "the link never moved to mybox-kore: \(w.mac.link(box)?.reconnectLine ?? "-")")
            #expect((moved.at ?? .seconds(999)) <= .seconds(10), "moved after \(String(describing: moved.at))")
            #expect(!Devices.shared.picture().devices.contains { $0.kind == .box && $0.status != .connected })
            w.mac.closeWindow(box)
        }
    }

    @Test func c08BoxTailscaledComesBack() async throws {
        try await play("C8 box tailscaled back: kore-host moves back within seconds, the link follows") { w in
            let box = try await Self.liveBox(w)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net }) {
                w.mac.openWindow(box)
            }
            await w.step("tailscaled stopped on mybox", .event("systemctl stop tailscaled"), budget: .seconds(60), until: {
                box.onOwn && w.mac.link(box)?.isOnline == true
            }) { box.stopTailscaled() }
            let back = Moment(w.clock)
            let held = await w.step("tailscaled started again", .event("systemctl start tailscaled"), budget: .seconds(60), until: {
                back.note(!box.onOwn && w.net.node(box.ownIP)?.online == false && box.listening && w.mac.link(box)?.isOnline == true
                    && w.mac.link(box)?.route == .net, w.clock)
            }) {
                back.start(w.clock)
                box.startTailscaled()
            }
            print("MOVED C8 \(String(describing: back.at))")
            #expect(held, "kore-host stayed on Kore's own")
            #expect((back.at ?? .seconds(999)) <= .seconds(10), "back after \(String(describing: back.at))")
            await w.expectSettled(boxes: [box], phones: [], "back on Tailscale")
            w.mac.closeWindow(box)
        }
    }

    @Test func c09BoxMovesWithNothingOpen() async throws {
        try await play("C9 box moves both ways with no window open") { w in
            let box = try await Self.liveBox(w)
            await w.step("tailscaled stopped on mybox", .event("systemctl stop tailscaled"), until: { box.onOwn && box.listening }) { box.stopTailscaled() }
            await w.step("a mybox window opens", .event("window"), budget: .seconds(30), until: {
                w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net
            }) { w.mac.openWindow(box) }
            w.mac.closeWindow(box)
            await w.step("tailscaled started again", .event("systemctl start tailscaled"), until: { !box.onOwn && box.listening }) { box.startTailscaled() }
            await w.step("a mybox window opens again", .event("window"), budget: .seconds(30), until: {
                w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net
            }) { w.mac.openWindow(box) }
            await w.expectSettled(boxes: [box], phones: [], "back on Tailscale")
            w.mac.closeWindow(box)
        }
    }

    @Test func c10OwnNodeFoundByItsName() async throws {
        try await play("C10 own node never told to the Mac: found as mybox-kore, proven, kept") { w in
            let box = try await Self.liveBox(w)
            let id = box.device!.uuidString.lowercased()
            w.mac.directory.update {
                $0[id]?.nodeKeys = [box.nodeKey]
                $0[id]?.nodeKey = box.nodeKey
                $0[id]?.lastNodeKey = box.nodeKey
            }
            _ = try? w.mac.switcher.book.update { devices in
                if let i = devices.firstIndex(where: { $0.id == box.device }) { devices[i].nodeKeys = [box.nodeKey] }
            }
            await w.step("tailscaled stopped on mybox", .event("systemctl stop tailscaled"), until: { box.onOwn && box.listening }) { box.stopTailscaled() }
            await w.step("a mybox window opens", .event("window"), budget: .seconds(30), until: {
                w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net
            }) { w.mac.openWindow(box) }
            #expect(Self.entry(w, box)?.knownKeys.contains(box.ownKey) == true)
            #expect(w.mac.book.first { $0.id == box.device }?.nodeKeys.contains(box.ownKey) == true)
            w.mac.closeWindow(box)
        }
    }

    @Test func c11NothingReachesItThenOwnSignsIn() async throws {
        try await play("C11 own never signed in, tailscaled stops: gives up clearly, signs in, comes back") { w in
            let box = try await Self.liveBox(w, ownSignedIn: false)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.isOnline == true }) { w.mac.openWindow(box) }
            let line = { w.mac.link(box)?.reconnectLine ?? "" }
            await w.step("tailscaled stopped on mybox", .event("systemctl stop tailscaled"), budget: .seconds(900), until: {
                w.mac.link(box)?.gaveUp == true
            }) { box.stopTailscaled() }
            #expect(line() == "Can't reach mybox · tried the tailnet and SSH", "\(line())")
            #expect(box.ownTailnet?.signedIn != true)
            await w.step("Kore's own signs in on mybox", .event("box signed in"), budget: .seconds(60), until: {
                w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net && box.onOwn
            }) { box.signInOwn() }
            #expect(w.mac.link(box)?.gaveUp == false)
            w.mac.closeWindow(box)
        }
    }

    @Test func c12OwnRemovedInAdminWhileTailscaleOverrides() async throws {
        try await play("C12 own removed in admin while Tailscale overrides: said at once") { w in
            let box = try await Self.liveBox(w)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.isOnline == true }) { w.mac.openWindow(box) }
            await w.step("mybox-kore removed in the admin console", .event("admin remove")) { box.removeOwnInAdmin() }
            w.mac.closeWindow(box)
            await w.step("a mybox window opens again", .event("window"), until: {
                box.ownTailnet?.why == .loggedOut && Self.entry(w, box)?.own?.why == .loggedOut && box.ownTailnet?.page != nil
            }) { w.mac.openWindow(box) }
            await w.step("signed in again", .event("box signed in"), until: { box.ownTailnet?.signedIn == true && Self.entry(w, box)?.own?.signedIn == true }) {
                box.signInOwn()
            }
            w.mac.closeWindow(box)
        }
    }

    @Test func c13SSHNeverRidesKoresOwnOnTheMac() async throws {
        try await play("C13 Mac on Kore's own: SSH to a tailnet address never rides it") { w in
            var opened: [URL] = []
            let openURL = Devices.shared.openURL
            Devices.shared.openURL = { opened.append($0) }
            defer { Devices.shared.openURL = openURL }
            await w.koreNetOn()
            await w.step("Kore's own asks for its one sign-in", .event("first run"), until: { Devices.shared.picture().ownSignIn }) {}
            await w.step("Sign in pressed", .event("sign in"), until: { opened.count == 1 }) { Devices.shared.signIn() }
            await w.step("signed in", .event("signed in"), until: { Devices.shared.picture().own?.signedIn == true }) { w.mac.signInOwnTailnet() }
            let box = try await w.sshBox("mybox", sshOverTailnet: true)
            await w.onKoreNet(box)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.route == .net && w.mac.link(box)?.isOnline == true }) {
                w.mac.openWindow(box)
            }
            await w.step("Tailscale quit on the Mac", .event("Tailscale quit"), until: {
                w.mac.switcher.state == .sidecar && w.mac.link(box)?.route == .net && w.mac.link(box)?.isOnline == true
            }) { w.net.setState(w.mac.installedIP, .stopped) }
            let dialsBefore = w.mac.ssh.dialled.withLock { $0.count }
            await w.step("Tailscale stopped on mybox", .event("tailscale down"), budget: .seconds(900), until: {
                w.mac.link(box)?.gaveUp == true
            }) { box.stopTailscaled() }
            let line = w.mac.link(box)?.reconnectLine ?? ""
            #expect(line == "Can't reach mybox · tried the tailnet · SSH needs Tailscale on this Mac", "\(line)")
            let after = w.mac.ssh.dialled.withLock { Array($0.dropFirst(dialsBefore)) }
            #expect(!after.contains { $0.hasPrefix("100.") }, "SSH went to a tailnet address over Kore's own: \(after)")
            await w.step("Tailscale back on mybox", .event("tailscale up"), budget: .seconds(120), until: {
                w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net
            }) { box.startTailscaled() }
            w.mac.closeWindow(box)
        }
    }

    @Test func c16BoxTailscaleSignedOutThenIn() async throws {
        try await play("C16 box Tailscale signed out, own carries it; signed in, back") { w in
            let box = try await Self.liveBox(w)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net }) {
                w.mac.openWindow(box)
            }
            await w.step("tailscale logout on mybox", .event("tailscale logout"), budget: .seconds(60), until: {
                box.onOwn && w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net
            }) { box.signOutTailscale() }
            await w.step("tailscale up on mybox", .event("tailscale up"), budget: .seconds(60), until: {
                !box.onOwn && box.listening && w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net
            }) { box.signInTailscale() }
            await w.expectSettled(boxes: [box], phones: [], "back on Tailscale")
            w.mac.closeWindow(box)
        }
    }

    @Test func c17TailscaleInstalledLaterOnABox() async throws {
        try await play("C17 Tailscale installed later on an own-only box: it takes over") { w in
            await w.koreNetOn()
            let box = try await w.sshBox("mybox", tailscale: .stopped, beside: true, ownSignedIn: true, tailscaleInstalled: false)
            await w.onKoreNet(box)
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net && box.onOwn }) {
                w.mac.openWindow(box)
            }
            let moved = Moment(w.clock)
            await w.step("Tailscale installed and started on mybox", .event("install tailscale"), budget: .seconds(60), until: {
                moved.note(!box.onOwn && box.listening && w.net.node(box.ownIP)?.online == false && w.mac.link(box)?.isOnline == true
                    && w.mac.link(box)?.route == .net, w.clock)
            }) {
                moved.start(w.clock)
                box.installTailscale()
            }
            print("MOVED C17 \(String(describing: moved.at))")
            Self.slow(w, box, moved, "C17")
            #expect((moved.at ?? .seconds(999)) <= .seconds(10), "moved after \(String(describing: moved.at))")
            w.mac.closeWindow(box)
        }
    }

    @Test func c19SSHGoesToTheBoxsCurrentTailnetAddress() async throws {
        try await play("C19 SSH-only box re-registered: SSH via its current address") { w in
            await w.koreNetOn()
            let box = try await w.sshBox("mybox", sshOverTailnet: true)
            await w.onKoreNet(box)
            _ = try? await w.step("kore-host net off on mybox", .event("kore-host net off")) { try box.setNet(false) }
            await w.step("mybox re-registered on Tailscale as mybox-1", .event("re-register")) { box.reregisterTailscale("100.64.0.99") }
            await w.step("a mybox window opens", .event("window"), budget: .seconds(60), until: {
                w.mac.link(box)?.isOnline == true && w.mac.ssh.dialled.withLock { $0.last } == "100.64.0.99"
            }) { w.mac.openWindow(box) }
            if case .ssh? = w.mac.link(box)?.route {} else { Issue.record("not over SSH: \(String(describing: w.mac.link(box)?.route))") }
            w.mac.closeWindow(box)
        }
    }

    @Test func c30MacLoginBeforeTailscaleAnswers() async throws {
        try await play("C30 Mac login before Tailscale answers: no second node, no flap") { w in
            await w.koreNetOn()
            let box = try await w.sshBox("mybox")
            await w.onKoreNet(box)
            w.mac.quit()
            w.mac.tailscaleAnswers(false)
            let starts = w.mac.ownStarts
            var sawOwn = false
            w.mac.launch()
            _ = await w.settle(budget: .seconds(4)) {
                if w.mac.switcher.state == .sidecar { sawOwn = true }
                return false
            }
            #expect(w.mac.switcher.state == .choosing && w.mac.ownStarts == starts, "\(w.mac.switcher.state) starts \(w.mac.ownStarts - starts)")
            await w.step("Tailscale answers", until: {
                if w.mac.switcher.state == .sidecar { sawOwn = true }
                return w.mac.switcher.state == .installed
            }) { w.mac.tailscaleAnswers(true) }
            #expect(!sawOwn, "Kore's own carried the Mac meanwhile")
            await w.step("a mybox window opens", .event("window"), until: { w.mac.link(box)?.isOnline == true && w.mac.link(box)?.route == .net }) {
                w.mac.openWindow(box)
            }
            w.mac.closeWindow(box)
        }
    }
}
