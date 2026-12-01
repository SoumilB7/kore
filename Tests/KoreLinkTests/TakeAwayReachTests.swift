import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

/// Stopping, closing and lowering a chat's mode only take power away: a chat at Auto with Act
/// unlimited does them to a chat told Always allow, or in a mode above its own, while a message
/// or an answer stays out of reach (the owner, 2026-11-28).
extension AgentChannelTests.SendWakeTests {
    /// A chat of `cli` in the rig's window, named `title`, in `mode`.
    func target(_ rig: Rig, _ cli: String, _ title: String, mode: String) throws -> Chat {
        let tab = ChatTab()
        let chat = Chat(provider: try #require(Registry.provider(cli)), folder: rig.home.folder)
        tab.chat = chat
        rig.home.tabs.append(tab)
        chat.status.name = title
        chat.setMode(mode, remember: false)
        return chat
    }

    /// One call as the caller's agent makes it.
    func call(_ rig: Rig, _ command: String, _ args: [String: Any]) async throws -> (ok: Bool, code: String?, message: String, short: String?) {
        let channel = try #require(AgentChannel.current)
        return Rig.said(await channel.boxCall(chat: rig.caller.id.uuidString, command, args))
    }

    @Test(arguments: [("claude", "auto", "default"), ("codex", "approveForMe", "askForApproval")])
    func stopCloseAndLowerReachAnAlwaysAllowedChat(cli: String, mode: String, lower: String) async throws {
        let rig = try Rig([])
        defer { rig.finish() }
        rig.caller.setMode("auto", remember: false)
        let chat = try target(rig, cli, "Remote rig", mode: mode)
        chat.alwaysAllowed = true
        let id = chat.id.uuidString
        let freer = "That chat was told Always allow and this one wasn't: only you drive it."
        // A message and an answer stay out of reach, said as before.
        let sent = try await rig.send("Remote rig", "hello")
        #expect(!sent.ok && sent.code == "not_own" && sent.message == freer, "\(cli): \(sent)")
        let answered = try await call(rig, AgentCommand.answer.name, ["chat": id, "card": "c1", "deny": true])
        #expect(!answered.ok && answered.code == "not_own" && answered.message == freer, "\(cli): \(answered)")
        // A stop, a lower mode and a close reach it.
        let stopped = try await call(rig, "chat.stop", ["chat": id])
        #expect(stopped.ok && stopped.message == "Nothing was running.", "\(cli): \(stopped)")
        let lowered = try await call(rig, "chat.mode", ["chat": id, "to": lower])
        #expect(lowered.ok && lowered.message.hasPrefix("Mode "), "\(cli): \(lowered)")
        #expect(await until { chat.controls.activeMode.id == lower }, "\(cli): \(chat.controls.activeMode.id)")
        let closed = try await call(rig, "chat.close", ["chat": id])
        #expect(closed.ok && closed.message.hasPrefix("Closed"), "\(cli): \(closed)")
        #expect(!rig.tabs.contains { $0 === chat })
    }

    /// A chat whose mode is above the caller's: a message stays refused, a stop, a close and a
    /// lower mode reach it; a raise never does.
    @Test(arguments: [("claude", "bypassPermissions"), ("codex", "fullAccess")])
    func aChatInAHigherModeIsStoppedAndClosedNotSent(cli: String, mode: String) async throws {
        let rig = try Rig([])
        defer { rig.finish() }
        rig.caller.setMode("auto", remember: false)
        let chat = try target(rig, cli, "Wide open", mode: mode)
        let id = chat.id.uuidString
        let sent = try await rig.send("Wide open", "hello")
        #expect(!sent.ok && sent.code == "not_own" && sent.message == "That chat's mode is above this one's: only you drive it.", "\(cli): \(sent)")
        let stopped = try await call(rig, "chat.stop", ["chat": id])
        #expect(stopped.ok, "\(cli): \(stopped)")
        let closed = try await call(rig, "chat.close", ["chat": id])
        #expect(closed.ok && closed.message.hasPrefix("Closed"), "\(cli): \(closed)")
    }

    /// A chat told Always allow in a mode below the caller's is reached by a lower mode only: a
    /// raise, even to the caller's own mode, stays out of reach, said as before.
    @Test func anAlwaysAllowedChatIsNeverRaised() async throws {
        let rig = try Rig([])
        defer { rig.finish() }
        rig.caller.setMode("auto", remember: false)
        let chat = try target(rig, "claude", "Careful", mode: "default")
        chat.alwaysAllowed = true
        let raised = try await call(rig, "chat.mode", ["chat": chat.id.uuidString, "to": "auto"])
        #expect(!raised.ok && raised.code == "not_own" && raised.message == "That chat was told Always allow and this one wasn't: only you drive it.", "\(raised)")
        let same = try await call(rig, "chat.mode", ["chat": chat.id.uuidString, "to": "default"])
        #expect(!same.ok && same.code == "not_own", "\(same)")
        let lowered = try await call(rig, "chat.mode", ["chat": chat.id.uuidString, "to": "plan"])
        #expect(lowered.ok, "\(lowered)")
        #expect(await until { chat.controls.activeMode.id == "plan" }, "\(chat.controls.activeMode.id)")
    }

    /// Below Act unlimited a stop or a close of another chat is still refused.
    @Test func actLimitedStillStopsAndClosesOnlyItself() async throws {
        let rig = try Rig([])
        defer { rig.finish() }
        rig.caller.setMode("auto", remember: false)
        let chat = try target(rig, "claude", "Someone else", mode: "auto")
        chat.alwaysAllowed = true
        AgentGrants.set(.own, chat: rig.caller.id.uuidString)
        for command in ["chat.stop", "chat.close"] {
            let said = try await call(rig, command, ["chat": chat.id.uuidString])
            #expect(!said.ok && ["tier", "not_own"].contains(said.code ?? ""), "\(command): \(said)")
        }
        #expect(rig.tabs.contains { $0 === chat })
    }
}
