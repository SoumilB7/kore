import AgentTools
import AppKit
import Foundation
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// Arsenal's Window tier (the owner, 2026-12-04): everything the tier above it does, within the
/// caller's own window. A chat in another window is refused with the Workspace line; at Workspace
/// the same call reaches it. Through the call a box chat makes too (`boxCall`).
extension AgentChannelTests {
    @MainActor
    @Suite("Window's reach", .serialized)
    struct WindowScopeTests {
        typealias Rig = SendWakeTests.Rig

        /// The caller at Window, a chat beside it in its window, and one in another window.
        func rig(_ cli: String) throws -> (Rig, mate: Chat, far: Chat, () -> Void) {
            let rig = try Rig([], callerCLI: cli)
            AgentGrants.set(.own, chat: rig.caller.id.uuidString)
            let saved = ArsenalWindows.front
            ArsenalWindows.front = { _ in }
            let provider = try #require(Registry.provider(cli))
            let mate = Chat(provider: provider, folder: rig.home.folder)
            let tab = ChatTab()
            tab.chat = mate
            rig.home.tabs.append(tab)
            let other = try rig.other("b", [])
            let far = Chat(provider: provider, folder: other.folder)
            other.tabs[0].chat = far
            // Arsenal on, so the caller sees it (a chat off in another folder isn't there to it).
            AgentGrants.set(.watch, chat: far.id.uuidString)
            return (rig, mate, far, {
                // Held until the test ends: Kore's window list holds none.
                withExtendedLifetime(other) {}
                ArsenalWindows.front = saved
                rig.finish()
            })
        }

        func call(_ rig: Rig, _ name: String, _ args: [String: Any]) async throws -> (ok: Bool, code: String?, message: String) {
            let said = Rig.said(try await #require(AgentChannel.current).boxCall(chat: rig.caller.id.uuidString, name, args))
            return (said.ok, said.code, said.message)
        }

        static let otherWindow = AgentTools.otherWindowLine(has: "own")

        @Test(arguments: ["claude", "codex"]) func windowActsInItsWindowAndIsToldWorkspaceForAnother(cli: String) async throws {
            let (rig, mate, far, done) = try rig(cli)
            defer { done() }
            let (here, there) = (AgentReads.short(mate.id.uuidString), AgentReads.short(far.id.uuidString))
            // What was Workspace's alone now runs at Window, in its window.
            for name in AgentTools.driveCommands {
                #expect(AgentCommand.refusal(name, tier: .own) == nil, "\(name)")
                #expect(AgentTools.tierNeeded(name) == "own", "\(name)")
            }
            let calls: [(String, [String: Any])] = [
                ("chat.stop", [:]), ("tab.show", [:]), ("chat.rename", ["to": "Renamed"]), ("chat.remind", ["after": "45m"]),
            ]
            for (name, args) in calls {
                let ok = try await call(rig, name, args.merging(["chat": here]) { a, _ in a })
                #expect(ok.ok, "\(cli) \(name) in its window: \(ok.message)")
                let refused = try await call(rig, name, args.merging(["chat": there]) { a, _ in a })
                #expect(!refused.ok && refused.code == "tier" && refused.message == Self.otherWindow, "\(cli) \(name) elsewhere: \(refused.message)")
            }
            #expect(far.title != "Renamed")
            // Sending: the same.
            let sent = try await rig.send(here, "hello")
            #expect(sent.ok, "\(sent.message)")
            let notSent = try await rig.send(there, "hello")
            #expect(!notSent.ok && notSent.message == Self.otherWindow, "\(notSent.message)")
            // At Workspace, any window.
            AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
            let reached = try await call(rig, "chat.stop", ["chat": there])
            #expect(reached.ok, "\(reached.message)")
        }

        /// Asks: in its window to a chat at Window or above; another window's needs Workspace, and
        /// its chat Workspace too (it answers back across windows).
        @Test(arguments: ["claude", "codex"]) func asksStayInTheWindowAtWindow(cli: String) async throws {
            let (rig, mate, far, done) = try rig(cli)
            defer {
                ArsenalAsks.shared.reset()
                done()
            }
            AgentGrants.set(.own, chat: mate.id.uuidString)
            AgentGrants.set(.own, chat: far.id.uuidString)
            let asked = try await call(rig, "chat.ask", ["chat": AgentReads.short(mate.id.uuidString), "text": "Which file?"])
            #expect(asked.ok, "\(asked.message)")
            let elsewhere = try await call(rig, "chat.ask", ["chat": AgentReads.short(far.id.uuidString), "text": "Which file?"])
            #expect(!elsewhere.ok && elsewhere.message == Self.otherWindow, "\(elsewhere.message)")
            AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
            let below = try await call(rig, "chat.ask", ["chat": AgentReads.short(far.id.uuidString), "text": "Which file?"])
            #expect(!below.ok && below.message.contains("isn't at Workspace or above"), "\(below.message)")
        }

        /// Fetch: its window's folder at Window; another open folder needs Workspace.
        @Test func fetchTakesOnlyItsWindowsFolderAtWindow() async throws {
            let (rig, _, far, done) = try rig("claude")
            defer { done() }
            let theirs = far.folder.appendingPathComponent("notes.txt")
            try "theirs".write(to: theirs, atomically: true, encoding: .utf8)
            let refused = try await call(rig, "file.fetch", ["path": theirs.path])
            #expect(!refused.ok && refused.code == "tier" && refused.message.hasPrefix("A file outside this chat's window's folder needs Arsenal's Workspace tier"), "\(refused.message)")
        }

        /// Its tier, as every place says it: Read · Window · Workspace · Device.
        @Test func theTiersAreNamedReadWindowWorkspaceDevice() {
            #expect(["watch", "own", "drive", "device"].map(AgentTools.tierName) == ["Read", "Window", "Workspace", "Device"])
            #expect(Self.otherWindow.hasPrefix("A chat in another window needs Arsenal's Workspace tier; this chat has Window."))
        }
    }
}
