import AgentTools
import AppKit
import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Testing

@testable import KoreLink
@testable import KoreUI

/// The helper's ground rule (the owner via Kore-main, 2026-12-03): Kore puts "If anything is
/// unclear, or something can't be undone (deleting, overwriting), ask before doing it." in front
/// of a new chat's first message and each Arsenal message to a chat its sender opened; never in
/// the owner's own, nor in one to a chat the sender didn't open; no sender leaves it out. The
/// CLI reads it, the view leaves it out, copy and fork keep it. Claude and Codex alike.
extension AgentChannelTests {
    @MainActor
    @Suite("the helper's ground rule", .serialized)
    struct HelperRuleTests {
        typealias Rig = SendWakeTests.Rig
        static let rule = HelperRule.line

        func call(_ rig: Rig, _ name: String, _ args: [String: Any], as caller: Chat? = nil) async throws -> (ok: Bool, code: String?, message: String, short: String?) {
            let channel = try #require(AgentChannel.current)
            return Rig.said(await channel.boxCall(chat: (caller ?? rig.caller).id.uuidString, name, args))
        }

        func until(_ check: () -> Bool) async -> Bool {
            for _ in 0..<5000 where !check() { await Task.yield() }
            return check()
        }

        /// The helper's CLI (the one chat in the rig that starts one), once it's made.
        func helperCLI() async throws -> WakeBackend {
            _ = await until { !WakeBackend.made.isEmpty }
            return try #require(WakeBackend.made.last)
        }

        func chat(_ rig: Rig, short: String?) throws -> Chat { try #require(rig.tabs.first { AgentReads.short($0.id.uuidString) == short }) }

        /// One record says who is a helper, and whose (`ArsenalHelpers`): any opener for the delete
        /// guard, this caller for the ground rule and Act limited's rights, a turn for a rollback.
        @Test func oneRecordSaysWhoIsAHelperAndWhose() {
            let opened = ArsenalOpener(by: "k-lead", turn: "t1")
            #expect(ArsenalHelpers.isHelper(opened) && !ArsenalHelpers.isHelper(nil))
            #expect(ArsenalHelpers.isHelper(opened, of: "k-lead") && !ArsenalHelpers.isHelper(opened, of: "k-other") && !ArsenalHelpers.isHelper(nil, of: "k-lead"))
            #expect(ArsenalHelpers.opened(opened, by: "k-lead", in: ["t1", "t2"]) && !ArsenalHelpers.opened(opened, by: "k-lead", in: ["t2"]))
            #expect(!ArsenalHelpers.opened(opened, by: "k-other", in: ["t1"]) && !ArsenalHelpers.opened(ArsenalOpener(by: "k-lead", turn: nil), by: "k-lead", in: ["t1"]))
        }

        @Test func theRuleGoesInFrontOnceAndNeverOfACommand() {
            #expect(HelperRule.applied("tidy the folder") == Self.rule + "\n\ntidy the folder")
            #expect(HelperRule.applied(Self.rule + "\n\ntidy") == Self.rule + "\n\ntidy")
            #expect(HelperRule.applied("/compact") == "/compact" && HelperRule.applied("!rm x") == "!rm x" && HelperRule.applied("  ") == "  ")
            #expect(HelperRule.shown(Self.rule + "\n\ntidy the folder") == "tidy the folder" && HelperRule.shown("tidy") == "tidy")
            // The view leaves it out before a "From …:" lead too; a Kore report is never touched.
            let sender = MessageSender(kind: .chat, key: "k", name: "Lead", short: "abcd1234")
            #expect(MessageSender.shownText(Self.rule + "\n\nFrom Lead: go", sender: sender) == "go")
            #expect(MessageSender.shownText(Self.rule + "\n\ngo", sender: nil) == "go")
            // No opt-out: no tool takes one.
            #expect(AgentTools.tools().allSatisfy { !$0.args.contains { $0.0 == "rules" } })
        }

        @Test(arguments: ["claude", "codex"])
        func aNewChatsFirstMessageAndSendsToItCarryTheRuleHiddenInTheView(cli: String) async throws {
            let rig = try Rig([], callerCLI: cli)
            defer { rig.finish() }
            rig.caller.setMode(cli == "codex" ? "fullAccess" : "auto", remember: false)
            let made = try await call(rig, "chat.new", ["silent": true, "text": "clean up the old backups"])
            #expect(made.ok, "\(made)")
            let helper = try chat(rig, short: made.short)
            let backend = try await helperCLI()
            #expect(await until { backend.sent == [Self.rule + "\n\nclean up the old backups"] }, "\(backend.sent)")
            // In the view: only what the caller wrote. Its row keeps the whole text (copy, fork).
            let row = try #require(helper.transcript.entries.last { $0.kind == .user })
            #expect(row.text == Self.rule + "\n\nclean up the old backups")
            #expect(MessageSender.shownText(row.text, sender: row.sender) == "clean up the old backups")
            // A send to it: the rule again, whatever the caller passes (no opt-out).
            helper.status.setRunning(false)
            #expect(try await call(rig, "chat.send", ["chat": made.short ?? "", "text": "now the logs", "when": "now"]).ok)
            #expect(try await call(rig, "chat.send", ["chat": made.short ?? "", "text": "and the tmp", "rules": false, "when": "now"]).ok)
            #expect(await until { backend.sent.count == 3 }, "\(backend.sent)")
            #expect(Array(backend.sent.dropFirst()) == [Self.rule + "\n\nnow the logs", Self.rule + "\n\nand the tmp"], "\(backend.sent)")
            // The owner's own message never carries it.
            _ = helper.sendFromLink("my own words")
            #expect(await until { backend.sent.count == 4 } && backend.sent.last == "my own words", "\(backend.sent)")
        }

        @Test(arguments: ["claude", "codex"])
        func aChatItNoLongerOpenedGetsItsMessageAsWritten(cli: String) async throws {
            let rig = try Rig([], callerCLI: cli)
            defer { rig.finish() }
            rig.caller.setMode(cli == "codex" ? "fullAccess" : "auto", remember: false)
            // A "rules": false from an older caller is no opt-out: the rule stays.
            let quiet = try await call(rig, "chat.new", ["silent": true, "text": "first", "rules": false])
            let helper = try chat(rig, short: quiet.short)
            let backend = try await helperCLI()
            #expect(await until { backend.sent == [Self.rule + "\n\nfirst"] }, "\(backend.sent)")
            // The user took it over: no longer this chat's, so no rule, and its deletes its own.
            #expect(helper.isHelper && helper.isHelper(of: Workspace.openerKey(rig.caller)))
            helper.takeOver()
            #expect(!helper.isHelper && !helper.isHelper(of: Workspace.openerKey(rig.caller)))
            helper.status.setRunning(false)
            #expect(try await call(rig, "chat.send", ["chat": quiet.short ?? "", "text": "as written"]).ok)
            #expect(await until { backend.sent.count == 2 } && backend.sent.last == "as written", "\(backend.sent)")
        }

        @Test func anAskToAChatItOpenedCarriesTheRule() async throws {
            let rig = try Rig([], callerCLI: "claude")
            defer { rig.finish() }
            rig.caller.setMode("auto", remember: false)
            let made = try await call(rig, "chat.new", ["silent": true])
            let helper = try chat(rig, short: made.short)
            helper.setMode("auto", remember: false)
            AgentGrants.set(.drive, chat: helper.id.uuidString)
            _ = helper.sendFromLink("start")
            let backend = try await helperCLI()
            #expect(await until { backend.sent == ["start"] })
            helper.status.setRunning(false)
            let asked = try await call(rig, "chat.ask", ["chat": made.short ?? "", "text": "which file?"])
            #expect(asked.ok, "\(asked)")
            #expect(await until { backend.sent.count == 2 } && backend.sent.last == Self.rule + "\n\nwhich file?", "\(backend.sent)")
            ArsenalAsks.shared.reset()
        }
    }
}
