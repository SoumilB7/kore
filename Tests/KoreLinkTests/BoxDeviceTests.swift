import AgentTools
import AppKit
import Foundation
import HostClient
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests {
    @MainActor
    @Suite("a box chat's Device: Touch ID, 24 hours; Arsenal-off chats across devices", .serialized)
    struct BoxDeviceTests {
        typealias Rig = MacPlaceTests.Rig

        @MainActor final class Owner {
            var now = Date(timeIntervalSince1970: 2_000_000_000)
            var here = true
            var asked: [String] = []
            var timers: [(at: Date, work: @MainActor () -> Void)] = []

            func tick() {
                let due = timers.filter { $0.at <= now }
                timers.removeAll { $0.at <= now }
                for timer in due { timer.work() }
            }
        }

        static func rig(_ cli: String) throws -> (Rig, Owner, () -> Void) {
            let rig = try Rig(cli)
            let owner = Owner()
            let kept = (ArsenalMemory.defaults, Arsenal.shared.now, Arsenal.shared.at, AgentChannel.serviceAsks)
            let domain = "kore-box-device-tests"
            UserDefaults.standard.removePersistentDomain(forName: domain)
            ArsenalMemory.defaults = try #require(UserDefaults(suiteName: domain))
            AgentGrants.install()
            Arsenal.shared.now = { owner.now }
            Arsenal.shared.presence = { reason in
                owner.asked.append(reason)
                return owner.here
            }
            Arsenal.shared.at = { date, work in owner.timers.append((date, work)) }
            AgentGrants.set(.off, chat: rig.boxChat.id.uuidString)
            Arsenal.shared.setAllowed(true)
            AgentChannel.readCues = [:]
            return (rig, owner, {
                Arsenal.shared.stopAll()
                Arsenal.shared.adopt(allowed: false)
                (ArsenalMemory.defaults, Arsenal.shared.now, Arsenal.shared.at, AgentChannel.serviceAsks) = kept
                Arsenal.shared.presence = { _ in false }
                AgentTaps.setAllowed = nil
                AgentTaps.setTier = nil
                AgentTaps.stopAll = nil
                AgentChannel.readCues = [:]
                UserDefaults.standard.removePersistentDomain(forName: domain)
                rig.finish()
            })
        }

        static func until(_ what: @autoclosure () -> Bool) async {
            for _ in 0..<2000 where !what() { await Task.yield() }
        }

        static func lines(_ chat: Chat, _ prefix: String) -> Int { chat.transcript.entries.count { $0.text.hasPrefix(prefix) } }

        @Test(arguments: ["claude", "codex"])
        func touchIDGivesABoxChatDeviceFor24Hours(cli: String) async throws {
            let (rig, owner, done) = try Self.rig(cli)
            defer { done() }
            let box = rig.boxChat
            let id = box.id.uuidString
            Arsenal.shared.choose(.own, box)
            #expect(box.arsenal == .own && AgentGrants.tier(chat: id) == .own)

            owner.here = false
            Arsenal.shared.choose(.device, box)
            await Self.until(Self.lines(box, "Arsenal Device wasn't given") == 1)
            #expect(owner.asked.count == 1 && owner.asked[0].contains("24 hours"), "\(owner.asked)")
            #expect(box.arsenal == .own && AgentGrants.tier(chat: id) == .own && Self.lines(box, "Arsenal Device wasn't given") == 1)

            owner.here = true
            Arsenal.shared.choose(.device, box)
            await Self.until(box.arsenal == .device)
            #expect(owner.asked.count == 2 && box.arsenal == .device && AgentGrants.tier(chat: id) == .device)
            #expect(owner.timers.map(\.at) == [owner.now.addingTimeInterval(Arsenal.deviceLease)])
            let ends = Int64(owner.now.addingTimeInterval(Arsenal.deviceLease).timeIntervalSince1970 * 1000)
            #expect(Arsenal.shared.deviceEnds(box) == ends)

            owner.now += Arsenal.deviceLease - 1
            #expect(AgentGrants.tier(chat: id) == .device)
            owner.now += 1
            #expect(AgentGrants.tier(chat: id) == .own)
            owner.tick()
            #expect(box.arsenal == .own && box.arsenalLast == .own && AgentGrants.tier(chat: id) == .own)
            #expect(Arsenal.shared.deviceEnded.contains(box.id) && Arsenal.shared.deviceEnds(box) == nil)
            #expect(Arsenal.shared.row(box).title == "Arsenal · Window · Device ended")
            let again = try #require(Arsenal.shared.tierItems(box).first)
            #expect(again.title == Arsenal.deviceEndedLine)

            again.action?()
            await Self.until(box.arsenal == .device)
            #expect(owner.asked.count == 3 && box.arsenal == .device && !Arsenal.shared.deviceEnded.contains(box.id))
            Arsenal.shared.choose(.drive, box)
            Arsenal.shared.choose(.device, box)
            await Self.until(owner.asked.count == 4)
            #expect(owner.asked.count == 4)
        }

        @Test(arguments: ["claude", "codex"])
        func aMacChatsDeviceIsAsItWas(cli: String) async throws {
            let (rig, owner, done) = try Self.rig(cli)
            defer { done() }
            let mac = try #require(rig.chats(rig.mac("app")).first)
            if cli == "codex" { mac.setMode(CodexModes.fullAccess, remember: false) }
            Arsenal.shared.choose(.device, mac)
            #expect(mac.arsenal == .device && owner.asked.isEmpty && owner.timers.isEmpty)
            owner.now += 3 * Arsenal.deviceLease
            owner.tick()
            #expect(AgentGrants.tier(chat: mac.id.uuidString) == .device && mac.arsenal == .device)
        }

        @Test(arguments: ["claude", "codex"])
        func neverByTheLinkNorAMove(cli: String) async throws {
            let (rig, owner, done) = try Self.rig(cli)
            defer { done() }
            let box = rig.boxChat
            let said = LinkControlActions.setArsenal("device", box)
            #expect(!said.ok && said.message == Arsenal.deviceHereLine && box.arsenal == nil, "\(said)")
            #expect(!Arsenal.shared.linkSet(.device, box) && box.arsenal == nil)
            let mac = try #require(rig.chats(rig.mac("app")).first)
            if cli == "codex" { mac.setMode(CodexModes.fullAccess, remember: false) }
            #expect(LinkControlActions.setArsenal("device", mac).ok && mac.arsenal == .device)

            Workspace.carryArsenal(.device, to: box)
            #expect(box.arsenal == .own && Arsenal.shared.deviceEnded.contains(box.id))
            #expect(owner.asked.isEmpty)
        }

        @Test(arguments: ["claude", "codex"])
        func keptAcrossARestartUntilItsTime(cli: String) async throws {
            let (rig, owner, done) = try Self.rig(cli)
            defer { done() }
            let box = rig.boxChat
            Arsenal.shared.choose(.device, box)
            await Self.until(box.arsenal == .device)
            let key = try #require(ArsenalMemory.key(box))
            #expect(ArsenalMemory.deviceUntil(key: key) == owner.now.addingTimeInterval(Arsenal.deviceLease))

            func restart() {
                box.arsenal = nil
                Arsenal.shared.deviceUntil = [:]
                owner.timers = []
                Arsenal.shared.restore(box, kept: true)
            }
            owner.now += 60 * 60
            restart()
            #expect(box.arsenal == .device && owner.timers.count == 1 && owner.asked.count == 1)
            owner.now += Arsenal.deviceLease
            restart()
            #expect(box.arsenal == .own && Arsenal.shared.deviceEnded.contains(box.id) && ArsenalMemory.deviceUntil(key: key) == nil)
            #expect(owner.asked.count == 1)
        }

        @Test func aTestNeverPutsACardOnTheScreen() {
            DeviceCardPanel.refusedInTests = []
            defer { DeviceCardPanel.refusedInTests = [] }
            var allowed: Bool?
            DeviceCardPanel.show(DeviceCardInfo(title: "Close \u{201C}x\u{201D}?", note: "", node: "", address: "", login: "", firstSeen: Date())) { allowed = $0 }
            #expect(DeviceCardPanel.inUnitTest && allowed == false && !DeviceCardPanel.isOpen && DeviceCardPanel.refusedInTests == ["Close \u{201C}x\u{201D}?"])
        }

        @Test(arguments: ["claude", "codex"])
        func anArsenalOffChatSaysItWasReadFromAfar(cli: String) async throws {
            let (rig, owner, done) = try Self.rig(cli)
            defer { done() }
            AgentGrants.set(.device, chat: rig.boxChat.id.uuidString)
            let mac = try #require(rig.chats(rig.mac("app")).first)
            let short = AgentReads.short(mac.id.uuidString)
            let line = "Read by \u{201C}\(AgentReads.title(rig.boxChat.title))\u{201D} on "
            for _ in 0..<3 {
                let read = await rig.said("kore_read_chat", ["chat": short])
                #expect(read.ok, "\(read.text)")
            }
            #expect(Self.lines(mac, line) == 1)
            owner.now += AgentChannel.readCueEvery
            _ = await rig.said("kore_read_chat", ["chat": short])
            #expect(Self.lines(mac, line) == 2)
            let open = try #require(rig.chats(rig.mac("lit")).first)
            AgentGrants.set(.watch, chat: open.id.uuidString)
            _ = await rig.said("kore_read_chat", ["chat": AgentReads.short(open.id.uuidString)])
            #expect(Self.lines(open, "Read by") == 0)
            let home = try #require(rig.chats(rig.mac("home")).first)
            AgentGrants.set(.device, chat: home.id.uuidString)
            let other = try #require(rig.chats(rig.mac("other")).first)
            let near = await rig.said(home, "kore_read_chat", ["chat": AgentReads.short(other.id.uuidString)])
            #expect(near.ok && Self.lines(other, "Read by") == 0, "\(near.text)")
            let peer = try rig.boxChat(in: rig.box, "bc2")
            _ = await rig.said(home, "kore_read_chat", ["chat": AgentReads.short(peer.id.uuidString)])
            #expect(Self.lines(peer, "Read by \u{201C}\(AgentReads.title(home.title))\u{201D} on this Mac") == 1)
        }

        @Test(arguments: ["claude", "codex"])
        func closingOrArchivingFromAfarAsksTheOwner(cli: String) async throws {
            let (rig, _, done) = try Self.rig(cli)
            defer { done() }
            let asks = DeviceAsks()
            var cards: [DeviceCardInfo] = []
            asks.present = { info, _ in cards.append(info) }
            asks.dismiss = {}
            asks.schedule = { _, _ in {} }
            AgentChannel.serviceAsks = { asks }
            AgentGrants.set(.device, chat: rig.boxChat.id.uuidString)
            func twoTabs(_ folder: String) throws -> Chat {
                let window = rig.mac(folder)
                let tab = ChatTab()
                tab.chat = Chat(provider: rig.provider, folder: window.folder)
                window.tabs.append(tab)
                return try #require(rig.chats(window).first)
            }
            let mac = try twoTabs("app")
            let short = AgentReads.short(mac.id.uuidString)

            func close(_ chat: String, then answer: Bool?) async -> MacPlaceTests.Said? {
                final class Held { var said: MacPlaceTests.Said? }
                let held = Held()
                Task { @MainActor in held.said = await rig.said("kore_close", ["chat": chat]) }
                await Self.until(held.said != nil || asks.showing != nil)
                if let answer, asks.showing != nil { asks.answer(answer) }
                await Self.until(held.said != nil)
                return held.said
            }
            let no = await close(short, then: false)
            #expect(cards.count == 1 && cards[0].title == "Close \u{201C}\(AgentReads.title(mac.title))\u{201D}?", "\(cards.map(\.title))")
            #expect(cards[0].note.hasPrefix("\u{201C}\(AgentReads.title(rig.boxChat.title))\u{201D} on "))
            #expect(no?.ok == false && no?.text.contains("the owner said no") == true, "\(no?.text ?? "-")")
            #expect(AgentReads.workspace(of: mac) != nil)
            let yes = await close(short, then: true)
            #expect(yes?.ok == true && cards.count == 2 && AgentReads.workspace(of: mac) == nil, "\(yes?.text ?? "-")")

            let lit = try twoTabs("lit")
            AgentGrants.set(.watch, chat: lit.id.uuidString)
            let closed = await close(AgentReads.short(lit.id.uuidString), then: nil)
            #expect(closed?.ok == true && cards.count == 2, "\(closed?.text ?? "-")")
            let mine = try twoTabs("mine")
            mine.arsenalOrigins = Chat.origins(madeBy: rig.boxChat)
            mine.opener = ArsenalOpener(by: Workspace.openerKey(rig.boxChat), turn: nil)
            let own = await close(AgentReads.short(mine.id.uuidString), then: nil)
            #expect(own?.ok == true && cards.count == 2, "\(own?.text ?? "-")")

            let home = try #require(rig.chats(rig.mac("home")).first)
            AgentGrants.set(.device, chat: home.id.uuidString)
            let peer = try rig.boxChat(in: rig.box, "bc2")
            final class Held { var said: MacPlaceTests.Said? }
            let held = Held()
            Task { @MainActor in held.said = await rig.said(home, "kore_archive", ["chat": AgentReads.short(peer.id.uuidString)]) }
            await Self.until(held.said != nil || asks.showing != nil)
            #expect(cards.count == 3 && cards[2].title == "Archive \u{201C}\(AgentReads.title(peer.title))\u{201D}?", "\(held.said?.text ?? "-")")
            asks.answer(false)
            await Self.until(held.said != nil)
            #expect(held.said?.ok == false && held.said?.text.hasPrefix("Not archived: the owner said no") == true, "\(held.said?.text ?? "-")")
            #expect(AgentReads.workspace(of: peer) != nil)
        }
    }
}
