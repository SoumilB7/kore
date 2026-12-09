import AgentTools
import AppKit
import Foundation
import HostClient
@testable import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests {
    @MainActor
    @Suite("new chats in another folder, and silent ones", .serialized)
    struct NewFolderSilentTests {
        typealias Rig = SendWakeTests.Rig

        final class Seen {
            var opened: [(FilePlace, Bool)] = []
            var fronted: [Workspace] = []
            var checked: [String] = []
            var made: [Workspace] = []
        }

        func rig(_ cli: String, tier: AgentTier = .device, past: [SessionSummary] = []) throws -> (Rig, Seen, () -> Void) {
            let rig = try Rig(past, callerCLI: cli)
            AgentGrants.set(tier, chat: rig.caller.id.uuidString)
            let seen = Seen()
            let saved = (ArsenalWindows.open, ArsenalWindows.front, ArsenalWindows.boxNames, ArsenalWindows.boxReady, ArsenalWindows.patience)
            ArsenalWindows.open = { place, quiet in
                seen.opened.append((place, quiet))
                if case .mac(let path) = place {
                    let workspace = Workspace(folder: URL(fileURLWithPath: path), restore: false)
                    seen.made.append(workspace)
                    rig.show(workspace)
                }
            }
            ArsenalWindows.front = { seen.fronted.append($0) }
            ArsenalWindows.boxNames = { [:] }
            ArsenalWindows.patience = 0
            return (rig, seen, {
                (ArsenalWindows.open, ArsenalWindows.front, ArsenalWindows.boxNames, ArsenalWindows.boxReady, ArsenalWindows.patience) = saved
                rig.finish()
            })
        }

        func call(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> (ok: Bool, code: String?, message: String, chat: String?) {
            let channel = try #require(AgentChannel.current)
            let line = await channel.boxCall(chat: rig.caller.id.uuidString, name, args)
            let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
            let data = object["data"] as? [String: Any] ?? [:]
            return (object["ok"] as? Bool == true, object["code"] as? String, (data["message"] ?? object["message"]) as? String ?? "", data["chat"] as? String)
        }

        static func state(_ window: Workspace, _ seen: Seen?) -> String {
            let tabs = window.tabs.map { $0.chat.map { "\($0.provider.id) \(AgentReads.short($0.id.uuidString))\($0.status.isRunning ? " running" : "") “\($0.title)” in \($0.folder.path)" } ?? "empty" }
            return "tabs \(tabs), opened \(seen.map { "\($0.opened.map(\.0))" } ?? "-")"
        }

        func chat(_ id: String?) -> Chat? { id.flatMap { AgentReads.chatsByID()[$0] } }

        func folder(_ rig: Rig, _ name: String) throws -> URL {
            let url = rig.root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        @Test(arguments: ["claude", "codex"]) func onlyDeviceOpensAChatInAnotherFolder(cli: String) async throws {
            for tier in [AgentTier.watch, .own, .drive] {
                let (rig, seen, done) = try rig(cli, tier: tier)
                defer { done() }
                let other = try rig.other("b", [])
                let said = try await call(rig, "chat.new", ["folder": other.folder.path])
                #expect(!said.ok && said.code == "tier", "\(tier): \(said)")
                #expect(said.message.hasPrefix("A chat in another folder needs Arsenal's Device tier; this chat has \(AgentTools.tierName(tier.rawValue))."), "\(said.message)")
                #expect(other.tabs.allSatisfy(\.isEmpty) && seen.opened.isEmpty, "\(tier): \(Self.state(other, seen))")
            }
            for tier in [AgentTier.device, .full] {
                let (rig, _, done) = try rig(cli, tier: tier)
                defer { done() }
                let other = try rig.other("b", [])
                let said = try await call(rig, "chat.new", ["folder": other.folder.path])
                let made = try #require(chat(said.chat), "\(tier): \(said)")
                #expect(said.ok && said.message == "Opened a \(rig.caller.provider.name) chat in b (\(AgentChannel.startsWith(made))).", "\(tier): \(said)")
                #expect(other.tabs.compactMap(\.chat).contains { $0.id.uuidString == said.chat })
            }
        }

        @Test func thePathMustBeAFolderWithTildeAndLinksResolved() async throws {
            let (rig, seen, done) = try rig("claude")
            defer { done() }
            let missing = try await call(rig, "chat.new", ["folder": rig.root.appendingPathComponent("nope").path])
            #expect(!missing.ok && missing.code == "no_window" && missing.message.hasSuffix("nope isn't there."), "\(missing)")
            let file = rig.root.appendingPathComponent("notes.txt")
            try Data("x".utf8).write(to: file)
            let notFolder = try await call(rig, "chat.new", ["folder": file.path])
            #expect(!notFolder.ok && notFolder.message.hasSuffix("notes.txt is a file, not a folder."), "\(notFolder)")
            let empty = try await call(rig, "chat.new", ["folder": " "])
            #expect(!empty.ok && empty.code == "invalid")
            let both = try await call(rig, "chat.new", ["folder": rig.root.path, "place": "mac"])
            #expect(!both.ok && both.code == "no_window" && both.message.hasPrefix("No Mac window for \(rig.root.path) · name a folder"), "\(both)")
            #expect(seen.opened.isEmpty)
            let other = try rig.other("b", [])
            let link = rig.root.appendingPathComponent("b-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other.folder)
            let linked = try await call(rig, "chat.new", ["folder": link.path])
            #expect(linked.ok && other.tabs.compactMap(\.chat).contains { $0.id.uuidString == linked.chat }, "\(linked)")
            let inner = try folder(rig, "app/inner")
            let relative = try await call(rig, "chat.new", ["folder": "inner"])
            #expect(relative.ok, "\(relative)")
            #expect(seen.opened.count == 1 && seen.opened[0].0 == .mac(ArsenalFetch.real(inner.path)))
            #expect(ArsenalFetch.real("~") == FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path)
        }

        @Test(arguments: ["claude", "codex"]) func anOpenWindowTakesTheTabAndANewOneOpens(cli: String) async throws {
            let (rig, seen, done) = try rig(cli)
            defer { done() }
            let other = try rig.other("b", [])
            let said = try await call(rig, "chat.new", ["folder": other.folder.path, "text": "hello"])
            let made = try #require(chat(said.chat), "\(said)")
            let short = AgentReads.short(made.id.uuidString)
            #expect(
                said.ok && said.message == "Opened a \(rig.caller.provider.name) chat in b (\(AgentChannel.startsWith(made))). "
                    + "Its CLI is starting: the message goes once it's up (kore_wait \(short) waits for it).", "\(said)")
            #expect(await OpenBox.soon { WakeBackend.made.contains { $0.sent.contains(HelperRule.applied("hello")) } })
            #expect(other.activeTab.chat === made && rig.home.activeTab.chat === rig.caller)
            #expect(seen.opened.isEmpty && seen.fronted.count == 1 && seen.fronted[0] === other)
            let c = try folder(rig, "c")
            let fresh = try await call(rig, "chat.new", ["folder": c.path])
            let freshChat = try #require(chat(fresh.chat), "\(fresh)")
            #expect(fresh.ok && fresh.message == "Opened a \(rig.caller.provider.name) chat in c (\(AgentChannel.startsWith(freshChat))).", "\(fresh)")
            #expect(seen.opened.count == 1 && seen.opened[0].0 == .mac(ArsenalFetch.real(c.path)) && seen.opened[0].1 == false)
            let window = try #require(ArsenalWindows.shown(.mac(ArsenalFetch.real(c.path))))
            #expect(window.activeTab.chat?.id.uuidString == fresh.chat)
            #expect(seen.fronted.count == 1)
            let again = try await call(rig, "chat.new", ["folder": c.path])
            #expect(again.ok && seen.opened.count == 1 && window.tabs.count == 2, "\(again) \(Self.state(window, seen))")
        }

        @Test(arguments: ["claude", "codex"]) func aChatItOpenedInAnotherFolderIsListedReadAndWaitedOn(cli: String) async throws {
            let (rig, _, done) = try rig(cli)
            defer { done() }
            let other = try rig.other("b", [])
            let said = try await call(rig, "chat.new", ["folder": other.folder.path, "text": "hello", "silent": true])
            let made = try #require(chat(said.chat), "\(said)")
            let short = AgentReads.short(made.id.uuidString)
            #expect(AgentGrants.tier(chat: made.id.uuidString) == .off)
            let theirs = Chat(provider: try #require(Registry.provider(cli)), folder: other.folder)
            let tab = ChatTab()
            tab.chat = theirs
            other.tabs.append(tab)
            let all = AgentReads.chats(own: rig.caller.id.uuidString).map(\.short)
            #expect(all.contains(short) && all.contains(AgentReads.short(theirs.id.uuidString)), "\(all)")
            let seen = try await call(rig, "tx.read", ["chat": AgentReads.short(theirs.id.uuidString)])
            #expect(seen.ok, "\(seen)")
            AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
            let listed = try await call(rig, "chats.list", [:])
            #expect(listed.ok, "\(listed)")
            let ids = AgentReads.chats(own: rig.caller.id.uuidString).map(\.short)
            #expect(ids.contains(short) && !ids.contains(AgentReads.short(theirs.id.uuidString)), "\(ids)")
            let read = try await call(rig, "tx.read", ["chat": short])
            #expect(read.ok, "\(read)")
            let waited = try await call(rig, "chat.wait", ["chat": short, "timeout": 1])
            #expect(waited.ok, "\(waited)")
            let sent = try await call(rig, "chat.send", ["chat": short, "text": "again"])
            #expect(sent.ok && (sent.message == "Sent." || sent.message.hasPrefix("Queued")), "\(sent)")
            let refused = try await call(rig, "tx.read", ["chat": AgentReads.short(theirs.id.uuidString)])
            #expect(!refused.ok, "\(refused)")
        }

        @Test(arguments: ["claude", "codex"]) func itStartsWithArsenalOffCappedAndMadeByTheCaller(cli: String) async throws {
            FullAccessReachTests.rememberFullAccess()
            defer { ModeMemory.standIn = nil }
            let (rig, _, done) = try rig(cli)
            defer { done() }
            let (low, remembered) = cli == "claude" ? ("acceptEdits", "auto") : ("askForApproval", "approveForMe")
            rig.caller.setMode(low, remember: false)
            await rig.caller.modeSettled()
            let other = try rig.other("b", [])
            let said = try await call(rig, "chat.new", ["folder": other.folder.path])
            let made = try #require(chat(said.chat), "\(said)")
            #expect(AgentGrants.tier(chat: made.id.uuidString) == .off)
            #expect(made.controls.mode != remembered && made.noFreer(than: rig.caller), "\(made.controls.mode)")
            #expect(made.arsenalStarted(by: rig.caller) && made.arsenalOrigins == Chat.origins(madeBy: rig.caller))
            let higher = try await call(rig, "chat.new", ["folder": other.folder.path, "mode": remembered])
            #expect(!higher.ok && higher.message == "Only you can start a chat above your own mode.", "\(higher)")
        }

        @Test func itCountsTowardTheNewChatLimits() async throws {
            let (rig, _, done) = try rig("claude")
            defer { done() }
            let other = try rig.other("b", [])
            for n in 1...ArsenalRules.madeOpen {
                let said = try await call(rig, "chat.new", ["folder": other.folder.path])
                #expect(said.ok, "\(n): \(said)")
            }
            let over = try await call(rig, "chat.new", ["folder": other.folder.path])
            #expect(!over.ok && over.code == "limit", "\(over)")
        }

        @Test(arguments: ["claude", "codex"]) func silentKeepsTheTabInFrontAndNothingComesForward(cli: String) async throws {
            let (rig, seen, done) = try rig(cli)
            defer { done() }
            let key = NSApp.keyWindow
            let own = try await call(rig, "chat.new", ["silent": true])
            #expect(own.ok && rig.home.activeTab.chat === rig.caller, "\(own)")
            #expect(rig.home.tabs.compactMap(\.chat).contains { $0.id.uuidString == own.chat })
            let other = try rig.other("b", [])
            let shown = try #require(other.start(provider: "claude", model: nil, select: true))
            let front = other.activeID
            let said = try await call(rig, "chat.new", ["folder": other.folder.path, "silent": true])
            #expect(said.ok && other.activeID == front && other.activeTab.chat === shown, "\(said)")
            #expect(other.tabs.last?.chat?.id.uuidString == said.chat)
            let c = try folder(rig, "c")
            let fresh = try await call(rig, "chat.new", ["folder": c.path, "silent": true])
            #expect(fresh.ok && seen.opened.count == 1 && seen.opened[0].1 == true, "\(fresh)")
            #expect(seen.fronted.isEmpty && rig.home.activeTab.chat === rig.caller)
            #expect(NSApp.keyWindow === key && other.activeID == front)
        }

        @Test(arguments: ["claude", "codex"]) func fiveSilentOpensStayLight(cli: String) async throws {
            let (rig, _, done) = try rig(cli)
            defer { done() }
            let other = try rig.other("b", [])
            _ = other.start(provider: cli, model: nil, select: true)
            let front = other.activeID
            let key = NSApp.keyWindow
            let clock = ContinuousClock()
            var each: [Duration] = []
            for _ in 0..<5 {
                let start = clock.now
                let said = try await call(rig, "chat.new", ["folder": other.folder.path, "silent": true])
                each.append(clock.now - start)
                #expect(said.ok, "\(said)")
                #expect(other.activeID == front && NSApp.keyWindow === key)
            }
            let total = each.reduce(.zero, +)
            print("silent opens (\(cli)): each \(each.map { String(format: "%.2f", Double($0.components.attoseconds) / 1e15 + Double($0.components.seconds) * 1e3) }) ms; main thread for five: \(total)")
            let made = other.tabs.dropFirst().compactMap(\.chat)
            #expect(made.count == 5 && made.allSatisfy { !$0.status.isRunning }, "\(Self.state(other, nil))")
            #expect(total < .milliseconds(500), "\(total)")
        }

        @Test func silentOpenAndWakeKeepTheTabInFront() async throws {
            let (rig, seen, done) = try rig("claude", past: [SendWakeTests.login, SendWakeTests.button])
            defer { done() }
            _ = await rig.home.arsenalPast(fresh: true)
            let opened = try await call(rig, "chat.open", ["session": SendWakeTests.login.id, "silent": true])
            #expect(opened.ok && rig.home.activeTab.chat === rig.caller, "\(opened)")
            #expect(rig.tabs.contains { $0.listedId == SendWakeTests.login.id })
            let again = try await call(rig, "chat.open", ["session": SendWakeTests.login.id, "silent": true])
            #expect(again.ok && again.message == "It was open." && rig.home.activeTab.chat === rig.caller, "\(again)")
            let woken = try await call(rig, "chat.send", ["chat": "login button", "text": "hi", "silent": true])
            #expect(woken.ok && woken.message.hasPrefix("Opened “Fix the login button”."), "\(woken)")
            #expect(rig.home.activeTab.chat === rig.caller && rig.tabs.contains { $0.listedId == SendWakeTests.button.id })
            #expect(seen.opened.isEmpty && seen.fronted.isEmpty)
        }

        @Test func withoutSilentNothingChanged() async throws {
            let (rig, seen, done) = try rig("claude", tier: .drive, past: [SendWakeTests.login])
            defer { done() }
            let made = try await call(rig, "chat.new", [:])
            #expect(made.ok && made.message == "Opened a Claude chat." && rig.home.activeTab.chat?.id.uuidString == made.chat, "\(made)")
            rig.home.select(rig.home.tabs[0])
            _ = await rig.home.arsenalPast(fresh: true)
            let opened = try await call(rig, "chat.open", ["session": SendWakeTests.login.id])
            #expect(opened.ok && rig.home.activeTab.chat?.listedId == SendWakeTests.login.id, "\(opened)")
            rig.home.select(rig.home.tabs[0])
            let again = try await call(rig, "chat.open", ["session": SendWakeTests.login.id])
            #expect(again.message == "It was open: in front." && rig.home.activeTab.chat?.listedId == SendWakeTests.login.id)
            #expect(seen.opened.isEmpty && seen.fronted.isEmpty)
        }

        @Test func aBoxFolderNeedsABoxKoreHasConnected() async throws {
            let (rig, seen, done) = try rig("claude")
            defer { done() }
            let unknown = try await call(rig, "chat.new", ["folder": "nobox:~/x"])
            #expect(!unknown.ok && unknown.message == "Kore has no box named nobox.", "\(unknown)")
            ArsenalWindows.boxNames = { ["mybox": "mybox"] }
            ArsenalWindows.boxReady = { alias, _ in .failure(ArsenalWindows.notConnected(alias)) }
            let down = try await call(rig, "chat.new", ["folder": "mybox:~/x"])
            #expect(!down.ok && down.message == ArsenalWindows.notConnected("mybox").message && down.message.hasPrefix("Kore isn't connected to "), "\(down)")
            #expect(seen.opened.isEmpty)
            ArsenalWindows.boxReady = { _, path in
                seen.checked.append(path)
                return .success(path)
            }
            let opening = try await call(rig, "chat.new", ["folder": "mybox:~/x/../y", "silent": true])
            #expect(!opening.ok && opening.message.hasSuffix("isn't ready yet: ask again in a moment."), "\(opening)")
            #expect(seen.checked == ["~/y"] && seen.opened.count == 1 && seen.opened[0].0 == .box(alias: "mybox", path: "~/y") && seen.opened[0].1)
        }
    }
}
