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
    @Suite("windows closed by Arsenal", .serialized)
    struct WindowCloseTests {
        typealias Rig = SendWakeTests.Rig

        func rig(_ cli: String, tier: AgentTier) throws -> (Rig, () -> Void) {
            let rig = try Rig([], callerCLI: cli)
            AgentGrants.set(tier, chat: rig.caller.id.uuidString)
            StorylineSeams.setArchived = { _, _, _ in }
            return (rig, {
                StorylineSeams.setArchived = nil
                rig.finish()
            })
        }

        func window(_ rig: Rig, _ name: String) throws -> Workspace {
            let workspace = try rig.other(name + "-" + Self.tag(rig), [])
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            workspace.window = window
            rig.windows.append(window)
            return workspace
        }

        @discardableResult
        func chat(_ workspace: Workspace, _ cli: String, by opener: Chat?, _ n: Int = 0) throws -> Chat {
            let chat = Chat(provider: try #require(Registry.provider(cli)), folder: workspace.folder)
            chat.status.apply(.sessionIdentified("c105e\(n)ab-0000-4000-8000-00000000000\(n)"))
            chat.opener = opener.map { ArsenalOpener(by: Workspace.openerKey($0), turn: nil) }
            if let opener { chat.arsenalOrigins = Chat.origins(madeBy: opener) } else { AgentGrants.set(.watch, chat: chat.id.uuidString) }
            if let empty = workspace.tabs.first(where: \.isEmpty) {
                empty.chat = chat
            } else {
                let tab = ChatTab()
                tab.chat = chat
                workspace.tabs.append(tab)
            }
            return chat
        }

        func call(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> (ok: Bool, code: String?, message: String) {
            let channel = try #require(AgentChannel.current)
            let said = Rig.said(await channel.boxCall(chat: rig.caller.id.uuidString, name, args))
            return (said.ok, said.code, said.message)
        }

        func until(_ check: () -> Bool) async -> Bool {
            for _ in 0..<5000 where !check() { await Task.yield() }
            return check()
        }

        func short(_ chat: Chat) -> String { AgentReads.short(chat.id.uuidString) }

        static func tag(_ rig: Rig) -> String { String(rig.root.lastPathComponent.suffix(6)) }

        @Test(arguments: ["claude", "codex"]) func aHelpersWindowGoesWithItsLastTab(cli: String) async throws {
            for (tier, command) in [(AgentTier.own, "chat.archive"), (.drive, "chat.archive"), (.drive, "chat.close"), (.device, "chat.close")] {
                let (rig, done) = try rig(cli, tier: tier)
                defer { done() }
                let other = try window(rig, "helper")
                let helper = try chat(other, cli, by: rig.caller)
                let said = try await call(rig, command, ["chat": short(helper)])
                #expect(said.ok, "\(tier) \(command): \(said)")
                #expect(await until { other.isClosed }, "\(tier) \(command): the window stayed")
                #expect(said.message.contains("Closed the helper-\(Self.tag(rig)) window."), "\(said.message)")
            }
        }

        @Test(arguments: ["claude", "codex"]) func aWindowWithTheUsersTabIsTheirsBelowDevice(cli: String) async throws {
            for tier in [AgentTier.drive, .device] {
                let (rig, done) = try rig(cli, tier: tier)
                defer { done() }
                let other = try window(rig, "theirs")
                let users = try chat(other, cli, by: nil)
                let said = try await call(rig, "chat.close", ["chat": short(users)])
                if tier == .device {
                    let gone = await until { other.isClosed }
                    #expect(said.ok && gone, "\(said)")
                } else {
                    #expect(!said.ok && said.message.contains("last tab, in a window this chat didn't open all of"), "\(said)")
                    #expect(!other.isClosed && other.tabs.contains { $0.chat === users })
                }
            }
        }

        @Test(arguments: ["claude", "codex"]) func eachTierClosesWhatItsRuleAllows(cli: String) async throws {
            do {
                let (rig, done) = try rig(cli, tier: .watch)
                defer { done() }
                let other = try window(rig, "mine")
                try chat(other, cli, by: rig.caller)
                let said = try await call(rig, "window.close", ["window": "mine" + "-" + Self.tag(rig)])
                #expect(!said.ok && said.code == "tier" && !other.isClosed, "\(said)")
            }
            for tier in [AgentTier.own, .drive] {
                let (rig, done) = try rig(cli, tier: tier)
                defer { done() }
                let mine = try window(rig, "mine")
                try chat(mine, cli, by: rig.caller, 0)
                try chat(mine, cli, by: rig.caller, 1)
                let closed = try await call(rig, "window.close", ["window": "mine" + "-" + Self.tag(rig)])
                let gone = await until { mine.isClosed }
                #expect(closed.ok && closed.message == "Closed the mine-\(Self.tag(rig)) window." && gone, "\(tier): \(closed)")
                let empty = try window(rig, "empty")
                let emptied = try await call(rig, "window.close", ["window": "empty" + "-" + Self.tag(rig)])
                let emptyGone = await until { empty.isClosed }
                #expect(emptied.ok && emptyGone, "\(tier): \(emptied)")
                let mixed = try window(rig, "mixed")
                try chat(mixed, cli, by: rig.caller, 0)
                try chat(mixed, cli, by: nil, 1)
                let refused = try await call(rig, "window.close", ["window": "mixed" + "-" + Self.tag(rig)])
                #expect(!refused.ok && refused.code == "not_own" && refused.message.hasPrefix("That window has tabs this chat didn't open"), "\(tier): \(refused)")
                let another = try window(rig, "another")
                let elsewhere = Chat(provider: try #require(Registry.provider(cli)), folder: rig.home.folder)
                try chat(another, cli, by: elsewhere, 3)
                let others = try await call(rig, "window.close", ["window": "another" + "-" + Self.tag(rig)])
                #expect(!others.ok && others.code == "not_own", "\(tier): \(others)")
                #expect(!mixed.isClosed && !another.isClosed)
            }
            let (rig, done) = try rig(cli, tier: .device)
            defer { done() }
            let theirs = try window(rig, "theirs")
            try chat(theirs, cli, by: nil)
            let said = try await call(rig, "window.close", ["window": "theirs" + "-" + Self.tag(rig)])
            let gone = await until { theirs.isClosed }
            #expect(said.ok && gone, "\(said)")
        }

        @Test func aBoxsWindowNeedsDevice() async throws {
            for tier in [AgentTier.own, .drive, .device] {
                let (rig, done) = try rig("claude", tier: tier)
                defer { done() }
                let box = BoxBinding(alias: "wclose-\(UUID().uuidString.prefix(6))", folder: "/home/me/site")
                let workspace = Workspace(folder: box.folderURL, restore: false, box: box)
                let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
                window.isReleasedWhenClosed = false
                workspace.window = window
                rig.windows.append(window)
                defer { workspace.window = nil }
                let name = try #require(workspace.boxFolder)
                let said = try await call(rig, "window.close", ["window": name])
                if tier == .device {
                    #expect(!said.ok && said.code == "refused" && said.message == "\(NodeNames.name(box.alias)) can't be reached now.", "\(said)")
                    #expect(!workspace.isClosed)
                } else {
                    #expect(!said.ok && said.code == "tier" && said.message == AgentTools.otherDeviceLine(has: tier.rawValue), "\(tier): \(said)")
                }
            }
        }

        @Test(arguments: ["claude", "codex"]) func anythingThatWouldBeLostKeepsTheWindow(cli: String) async throws {
            let holds: [(String, (Chat) -> Void, String)] = [
                ("working", { $0.status.setRunning(true) }, "It's working"),
                ("a draft", { $0.draft = "half a thought" }, "text not sent"),
                ("a card", { $0.approvals.apply(.approvalRequested(Approval(id: "r1", title: "Allow git push?", detail: nil, body: "git push", canAlwaysAllow: false, questions: []))) }, "A card in it waits"),
            ]
            for (what, make, says) in holds {
                let (rig, done) = try rig(cli, tier: .device)
                defer { done() }
                let other = try window(rig, "busy")
                let held = try chat(other, cli, by: rig.caller)
                make(held)
                let said = try await call(rig, "window.close", ["window": "busy" + "-" + Self.tag(rig)])
                #expect(!said.ok && said.code == "refused" && said.message.contains(says), "\(what): \(said)")
                let closing = try await call(rig, "chat.close", ["chat": short(held)])
                #expect(!closing.ok && closing.message.contains(says), "\(what): \(closing)")
                #expect(!other.isClosed && other.tabs.contains { $0.chat === held }, "\(what)")
                held.status.setRunning(false)
            }
        }

        @Test func aBoxsWindowIsHeldOnTheMacFirst() async throws {
            let (rig, done) = try rig("claude", tier: .device)
            defer { done() }
            let box = BoxBinding(alias: "wheld-\(UUID().uuidString.prefix(6))", folder: "/home/me/site")
            let workspace = Workspace(folder: box.folderURL, restore: false, box: box)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            workspace.window = window
            rig.windows.append(window)
            defer { workspace.window = nil }
            let held = try chat(workspace, "claude", by: rig.caller)
            held.draft = "half a thought"
            let said = try await call(rig, "window.close", ["window": try #require(workspace.boxFolder)])
            #expect(!said.ok && said.code == "refused" && said.message.contains("text not sent"), "\(said)")
            #expect(!workspace.isClosed)
        }

        @Test(arguments: ["claude", "codex"]) func aPhonesForcedCloseKeepsWhatWouldBeLost(cli: String) async throws {
            let (rig, done) = try rig(cli, tier: .watch)
            defer { done() }
            let other = try window(rig, "phone")
            let kept = try chat(other, cli, by: nil)
            let carded = try chat(other, cli, by: nil, 1)
            kept.draft = "half a thought"
            #expect(other.linkCloseWindow(force: true) == .held("\u{201C}\(kept.title)\u{201D}: Its composer has text not sent."))
            #expect(other.linkClose(try #require(other.tab(of: kept)), force: true) == .held("\u{201C}\(kept.title)\u{201D}: Its composer has text not sent."))
            kept.draft = ""
            carded.approvals.apply(.approvalRequested(Approval(id: "r1", title: "Allow git push?", detail: nil, body: "git push", canAlwaysAllow: false, questions: [])))
            #expect(Workspace.phoneHeld(other.tabs)?.contains("A card in it waits") == true, "a group close plans every member first")
            #expect(!other.isClosed && other.tabs.count == 2)
            carded.approvals.apply(.approvalWithdrawn("r1"))
            #expect(Workspace.phoneHeld(other.tabs) == nil)
        }

        @Test func neverItsOwnWindowOrKoresLast() async throws {
            let (rig, done) = try rig("claude", tier: .device)
            defer { done() }
            let own = try await call(rig, "window.close", ["window": rig.home.folder.path])
            #expect(!own.ok && own.message == "That's this chat's own window." && !rig.home.isClosed, "\(own)")
            let other = try window(rig, "last")
            let saved = Workspace.arsenalOpenWindows
            Workspace.arsenalOpenWindows = { [other] }
            defer { Workspace.arsenalOpenWindows = saved }
            let last = try await call(rig, "window.close", ["window": "last" + "-" + Self.tag(rig)])
            #expect(!last.ok && last.message == "It's Kore's last window: only you close it." && !other.isClosed, "\(last)")
        }

        @Test func aWindowIsNamedOnceOrNotAtAll() async throws {
            let (rig, done) = try rig("claude", tier: .device)
            defer { done() }
            let none = try await call(rig, "window.close", ["window": "nowhere"])
            #expect(!none.ok && none.code == "no_window" && none.message == "No Kore window is called nowhere.", "\(none)")
            let blank = try await call(rig, "window.close", ["window": " "])
            #expect(!blank.ok && blank.code == "invalid", "\(blank)")
            let a = try window(rig, "a/twin")
            let b = try window(rig, "b/twin")
            let both = try await call(rig, "window.close", ["window": "twin-" + Self.tag(rig)])
            #expect(!both.ok && both.code == "ambiguous" && both.message.hasPrefix("Several windows go by that name"), "\(both)")
            let one = try await call(rig, "window.close", ["window": b.folder.path])
            let gone = await until { b.isClosed }
            #expect(one.ok && gone && !a.isClosed, "\(one)")
        }
    }
}
