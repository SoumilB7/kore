import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// Deleting archived chats for good (the owner via Kore-main, 2026-12-03): what goes and what
/// stays (and why), the confirm's words, each CLI's delete and Kore's records after; only the
/// owner's History does it. The chats' files are the test's own (a temp folder), never a CLI's home.
extension AgentChannelTests {
    @MainActor
    @Suite("deleting archived chats for good", .serialized)
    struct ArchiveDeleteTests {
        typealias Rig = SendWakeTests.Rig

        static func archived(_ id: String, _ agent: SessionSummary.Agent, _ title: String) -> SessionSummary {
            SessionSummary(id: id, agent: agent, title: title, updated: Date(timeIntervalSince1970: 1_787_000_000), archived: true)
        }
        static let old = archived("5e55d0a1-0000-4000-8000-000000000001", .claude, "Old refunds")
        static let plan = archived("019a2b3c-4d5e-7f00-8000-00000000d0a2", .codex, "Old plan")

        /// The rig, each archived chat's files made in it, and the CLIs' deletes recorded.
        final class Deletes {
            var files: [String: [URL]] = [:]
            var calls: [String] = []
            var refuse: Set<String> = []
        }

        func rig(_ past: [SessionSummary]) async throws -> (Rig, Deletes, () -> Void) {
            let rig = try Rig(past)
            let deletes = Deletes()
            for session in past where session.archived {
                let file = rig.root.appendingPathComponent("\(session.id).jsonl")
                try Data(repeating: 0x61, count: 64_000).write(to: file)
                deletes.files[session.id] = [file]
            }
            StorylineSeams.sessionFiles = { _, id in deletes.files[id] ?? [] }
            StorylineSeams.deleteSession = { provider, id in
                if deletes.refuse.contains(id) { return "Codex didn't delete it." }
                deletes.calls.append("\(provider) \(id.prefix(8))")
                return SessionDelete.remove(deletes.files[id] ?? []) ? nil : "Its files couldn't all be removed."
            }
            await rig.home.refresh()
            return (rig, deletes, {
                StorylineSeams.sessionFiles = nil
                StorylineSeams.deleteSession = nil
                rig.finish()
            })
        }

        @Test func archivedChatsGoAndOpenOrUnarchivedOnesStayAndSayWhy() async throws {
            let (rig, deletes, done) = try await rig([Self.old, Self.plan, SendWakeTests.login, SendWakeTests.button])
            defer { done() }
            // The login chat open in a tab (as an agent's open, or the owner's, makes it).
            let opened = Rig.said(await AgentChannel.current!.boxCall(chat: rig.caller.id.uuidString, "chat.open", ["session": SendWakeTests.login.id, "silent": true]))
            #expect(opened.ok, "\(opened)")
            var login = SendWakeTests.login
            login.archived = true
            let plan = rig.home.archiveDeletion([Self.old, Self.plan, login, SendWakeTests.button])
            #expect(plan.going.map(\.id) == [Self.old.id, Self.plan.id])
            #expect(plan.staying.map(\.why) == ["it's open in a tab", "it isn't archived"])
            #expect(plan.bytes >= 128_000, "\(plan.bytes)")
            let question = Workspace.deleteQuestion(plan)
            #expect(question.title == "Delete 2 chats for good?")
            #expect(question.detail.hasPrefix("Frees \(SessionDelete.shown(plan.bytes)). ") && question.detail.contains("can't be undone"), "\(question.detail)")
            #expect(question.detail.hasSuffix("Kept: “Fix the login page”: it's open in a tab; “Fix the login button”: it isn't archived."), "\(question.detail)")
            #expect(Workspace.deleteQuestion(.init(going: [Self.old], staying: [], bytes: 3_100_000_000)).title == "Delete “Old refunds” for good?")

            // Each CLI's own delete; the rows go, the files with them.
            for session in plan.going { #expect(await rig.home.deleteForGood(session) == nil) }
            #expect(deletes.calls == ["claude 5e55d0a1", "codex 019a2b3c"])
            #expect(deletes.files.values.joined().allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
            #expect(!rig.home.chats.contains { [Self.old.id, Self.plan.id].contains($0.id) })
            #expect(rig.home.chats.contains { $0.id == SendWakeTests.login.id } && rig.tabs.contains { $0.listedId == SendWakeTests.login.id })
        }

        /// One its CLI won't delete stays listed, and says so.
        @Test func aRefusedDeleteStaysListed() async throws {
            let (rig, deletes, done) = try await rig([Self.plan])
            defer { done() }
            deletes.refuse = [Self.plan.id]
            #expect(await rig.home.deleteForGood(Self.plan) == "Codex didn't delete it.")
            #expect(rig.home.chats.contains { $0.id == Self.plan.id } && FileManager.default.fileExists(atPath: deletes.files[Self.plan.id]![0].path))
        }

        /// Never from under a chat: a fork open from it (its CLI hasn't made the fork's own files
        /// yet), in any window, keeps it.
        @Test func aForkOpenFromItKeepsIt() async throws {
            let (rig, _, done) = try await rig([Self.old])
            defer { done() }
            let other = try rig.other("b", [])
            other.tabs[0].chat = Chat(provider: try #require(Registry.provider("claude")), folder: other.folder, fork: ForkPoint(from: Self.old.id, at: "m1"))
            #expect(rig.home.deleteHold(Self.old) == "an open fork reads its history")
            other.tabs[0].chat = nil
            #expect(rig.home.deleteHold(Self.old) == nil)
        }

        /// Only the owner deletes: no Arsenal tool or command, no `kore` verb, no link control.
        @Test func noAgentToolVerbOrLinkPathDeletesAChat() {
            #expect(!AgentTools.tools().contains { $0.command.contains("delete") || $0.name.contains("delete") })
            #expect(!AgentCommand.all.contains { $0.name.contains("delete") })
            #expect(!ControlKind.allCases.contains { $0.rawValue.hasPrefix("history.") && $0.rawValue.contains("delete") || $0.rawValue.hasPrefix("chat.") && $0.rawValue.contains("delete") })
        }
    }
}
