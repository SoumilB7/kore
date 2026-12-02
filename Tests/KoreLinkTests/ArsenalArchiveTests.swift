import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// kore_archive / kore_unarchive (the owner via Kore-main, 2026-12-01): an open chat's tab closes,
/// then History archives it; a past chat is archived in History; an unarchived one goes back to
/// History, not opened. Act limited: this chat (once its turn ends, never the user's own) and the
/// tabs it opened, and puts back what it archived; Act unlimited: any chat at or below its mode, by
/// id only. Refused while it works or anything in it would be lost.
extension AgentChannelTests {
    @MainActor
    @Suite("archive over the channel", .serialized)
    struct ArsenalArchiveTests {
        typealias Rig = SendWakeTests.Rig
        static let login = SendWakeTests.login
        static let button = SendWakeTests.button
        static let refunds = SessionSummary(id: "019a2b3c-4d5e-7f00-8000-0000000000a4", agent: .codex, title: "Old refunds", updated: Date(timeIntervalSince1970: 1_787_000_000), archived: true)

        /// The CLIs' archives, as the seam records them (none of their own run).
        final class Archived {
            var calls: [String] = []
        }

        func rig() async throws -> (Rig, Archived, () -> Void) {
            let rig = try Rig([Self.login, Self.button, Self.refunds])
            let archived = Archived()
            StorylineSeams.setArchived = { provider, id, on in archived.calls.append("\(provider) \(id.prefix(8)) \(on)") }
            let saved = ArsenalWindows.front
            ArsenalWindows.front = { _ in }
            await rig.home.refresh()
            return (rig, archived, {
                StorylineSeams.setArchived = nil
                ArsenalWindows.front = saved
                rig.finish()
            })
        }

        /// One call as `caller`'s agent makes it (the rig's caller unless named).
        func call(_ rig: Rig, _ name: String, _ args: [String: Any], as caller: Chat? = nil) async throws -> (ok: Bool, code: String?, message: String, short: String?) {
            let channel = try #require(AgentChannel.current)
            return Rig.said(await channel.boxCall(chat: (caller ?? rig.caller).id.uuidString, name, args))
        }

        /// A past chat opened by the caller's agent (its opener the caller), its CLI's session resumed.
        func opened(_ rig: Rig, _ session: SessionSummary) async throws -> Chat {
            let said = try await call(rig, "chat.open", ["session": session.id, "silent": true])
            #expect(said.ok, "\(said)")
            return try #require(rig.tabs.first { $0.listedId == session.id })
        }

        func until(_ check: () -> Bool) async -> Bool {
            for _ in 0..<5000 where !check() { await Task.yield() }
            return check()
        }

        func row(_ rig: Rig, _ session: SessionSummary) -> SessionSummary? { rig.home.historyChats.first { $0.id == session.id } }

        @Test func readIsRefusedAndActLimitedArchivesOnlyTheTabsItOpened() async throws {
            let (rig, archived, done) = try await rig()
            defer { done() }
            let helper = try await opened(rig, Self.login)
            let users = try await opened(rig, Self.button)
            users.opener = nil
            AgentGrants.set(.watch, chat: rig.caller.id.uuidString)
            let read = try await call(rig, "chat.archive", ["chat": AgentReads.short(helper.id.uuidString)])
            #expect(!read.ok && read.message == AgentChannel.message(.tier), "\(read)")
            AgentGrants.set(.own, chat: rig.caller.id.uuidString)
            // The user's own chat: Act unlimited's.
            let theirs = try await call(rig, "chat.archive", ["chat": AgentReads.short(users.id.uuidString)])
            #expect(!theirs.ok && theirs.code == "not_own" && theirs.message == Chat.archiveLimitedLine, "\(theirs)")
            #expect(rig.tabs.contains { $0 === users })
            // Its own helper: closed, then archived in History.
            let mine = try await call(rig, "chat.archive", ["chat": AgentReads.short(helper.id.uuidString)])
            #expect(mine.ok && mine.message == Chat.archivedLine("Fix the login page", short: "5e55f00d"), "\(mine)")
            #expect(!rig.tabs.contains { $0 === helper })
            #expect(archived.calls == ["claude 5e55f00d true"] && row(rig, Self.login)?.archived == true)
            #expect(AgentCommand.archive.tier == .own && AgentTools.tierNeeded("chat.archive") == "own")
        }

        @Test func aChatArchivesItselfOnceItsTurnEndsButNeverTheUsersOwn() async throws {
            let (rig, archived, done) = try await rig()
            defer { done() }
            let helper = try await opened(rig, Self.login)
            let users = try await opened(rig, Self.button)
            users.opener = nil
            // The helper's CLI, as it takes a's message.
            #expect(try await call(rig, "chat.send", ["chat": AgentReads.short(helper.id.uuidString), "text": "work"]).ok)
            _ = await until { WakeBackend.made.contains { $0.sent.contains(HelperRule.applied("work")) } }
            let backend = try #require(WakeBackend.made.first { $0.sent.contains(HelperRule.applied("work")) })
            for chat in [helper, users] { AgentGrants.set(.own, chat: chat.id.uuidString) }
            let theirs = try await call(rig, "chat.archive", ["chat": "."], as: users)
            #expect(!theirs.ok && theirs.message == Chat.archiveOwnerLine, "\(theirs)")
            // Its own: said now, done as its turn ends.
            let itself = try await call(rig, "chat.archive", ["chat": "."], as: helper)
            #expect(itself.ok && itself.message == Chat.archiveAtEndLine, "\(itself)")
            #expect(helper.arsenalArchiveAtEnd && rig.tabs.contains { $0 === helper } && archived.calls.isEmpty)
            backend.sink.yield(.turnStarted("t1", origin: .user, at: .now))
            backend.sink.yield(.turnFinished("t1", .completed, duration: nil))
            #expect(await until { !rig.tabs.contains { $0 === helper } && !archived.calls.isEmpty }, "\(archived.calls)")
            #expect(archived.calls == ["claude 5e55f00d true"] && !helper.arsenalArchiveAtEnd)
            // Act unlimited archives the user's own.
            AgentGrants.set(.drive, chat: users.id.uuidString)
            let unlimited = try await call(rig, "chat.archive", ["chat": "."], as: users)
            #expect(unlimited.ok && unlimited.message == Chat.archiveAtEndLine, "\(unlimited)")
        }

        @Test func actUnlimitedArchivesByIdAtOrBelowItsModeAndTheHoldsStand() async throws {
            let (rig, archived, done) = try await rig()
            defer { done() }
            let users = try await opened(rig, Self.button)
            users.opener = nil
            let id = AgentReads.short(users.id.uuidString)
            let titled = try await call(rig, "chat.archive", ["chat": "login button"])
            #expect(!titled.ok && titled.code == "ambiguous" && titled.message.contains("never a title") && titled.message.contains(id), "\(titled)")
            // Freer than the caller: only the user archives it.
            users.alwaysAllowed = true
            let freer = try await call(rig, "chat.archive", ["chat": id])
            #expect(!freer.ok && freer.code == "not_own" && freer.message == users.freerLine(than: rig.caller), "\(freer)")
            users.alwaysAllowed = false
            // Something in it would be lost: held, as kore_close is.
            users.draft = "half a thought"
            let held = try await call(rig, "chat.archive", ["chat": id])
            #expect(!held.ok && held.message == "Its composer has text not sent.", "\(held)")
            users.draft = ""
            let ok = try await call(rig, "chat.archive", ["chat": id])
            #expect(ok.ok && !rig.tabs.contains { $0 === users } && archived.calls == ["claude 7a8b9c0d true"], "\(ok)")
        }

        @Test func pastChatsAndUnarchiveFollowTheTiers() async throws {
            let (rig, archived, done) = try await rig()
            defer { done() }
            AgentGrants.set(.own, chat: rig.caller.id.uuidString)
            // A past chat no tab has: Act unlimited's.
            let past = try await call(rig, "chat.archive", ["chat": String(Self.button.id.prefix(8))])
            #expect(!past.ok && past.message == Chat.archiveLimitedLine, "\(past)")
            let back = try await call(rig, "chat.unarchive", ["chat": String(Self.refunds.id.prefix(8))])
            #expect(!back.ok && back.message == Chat.unarchiveLimitedLine, "\(back)")
            // What it archived itself it puts back: in History, not opened.
            AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
            let helper = try await opened(rig, Self.login)
            AgentGrants.set(.own, chat: rig.caller.id.uuidString)
            #expect(try await call(rig, "chat.archive", ["chat": AgentReads.short(helper.id.uuidString)]).ok)
            let undone = try await call(rig, "chat.unarchive", ["chat": String(Self.login.id.prefix(8))])
            #expect(undone.ok && undone.message == "“Fix the login page” is back in History. kore open 5e55f00d opens it.", "\(undone)")
            #expect(row(rig, Self.login)?.archived == false && !rig.tabs.contains { $0.listedId == Self.login.id })
            // Act unlimited: any, by id.
            AgentGrants.set(.drive, chat: rig.caller.id.uuidString)
            let archivedPast = try await call(rig, "chat.archive", ["chat": String(Self.button.id.prefix(8))])
            #expect(archivedPast.ok && row(rig, Self.button)?.archived == true, "\(archivedPast)")
            let again = try await call(rig, "chat.archive", ["chat": String(Self.button.id.prefix(8))])
            #expect(!again.ok && again.message == "It's archived already.", "\(again)")
            let theirs = try await call(rig, "chat.unarchive", ["chat": String(Self.refunds.id.prefix(8))])
            #expect(theirs.ok && row(rig, Self.refunds)?.archived == false, "\(theirs)")
            #expect(archived.calls == ["claude 5e55f00d true", "claude 5e55f00d false", "claude 7a8b9c0d true", "codex 019a2b3c false"], "\(archived.calls)")
            let none = try await call(rig, "chat.archive", ["chat": "zzzzzzzz"])
            #expect(!none.ok && none.code == "no_chat", "\(none)")
        }

        /// A box's chat from a Mac chat: another device's, so Act device's, even a helper it opened.
        @Test func anotherDevicesChatNeedsActDevice() async throws {
            let rig = try ArsenalParityTests.Rig("claude")
            defer { rig.finish() }
            rig.open(.drive)
            rig.boxTarget.opener = ArsenalOpener(by: Workspace.openerKey(rig.macCaller), turn: nil)
            let channel = try #require(AgentChannel.current)
            let id = AgentReads.short(rig.boxTarget.id.uuidString)
            let unlimited = Rig.said(await channel.boxCall(chat: rig.macCaller.id.uuidString, "chat.archive", ["chat": id]))
            #expect(!unlimited.ok && unlimited.code == "tier" && unlimited.message.contains("A chat on another device needs Arsenal's Act device tier"), "\(unlimited)")
            AgentGrants.set(.device, chat: rig.macCaller.id.uuidString)
            // Past the tier: the box isn't reachable in the rig, so the close's hold answers.
            let device = Rig.said(await channel.boxCall(chat: rig.macCaller.id.uuidString, "chat.archive", ["chat": id]))
            #expect(!device.ok && device.message == "Its box can't be reached now: closing would leave it open there.", "\(device)")
            // Its own box's chat: the same device, Act limited's when it opened it.
            AgentGrants.set(.own, chat: rig.boxCaller.id.uuidString)
            rig.boxTarget.opener = ArsenalOpener(by: Workspace.openerKey(rig.boxCaller), turn: nil)
            let same = Rig.said(await channel.boxCall(chat: rig.boxCaller.id.uuidString, "chat.archive", ["chat": id]))
            #expect(!same.ok && same.message == "Its box can't be reached now: closing would leave it open there.", "\(same)")
        }
    }
}
