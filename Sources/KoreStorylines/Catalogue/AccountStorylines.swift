import AppKit
import Foundation
import KoreCore
import KoreUI
import src

final class AccountPopup: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }

    static func script(_ provider: String) -> CLIScript {
        let commands = [
            SlashCommand(name: "compact", description: "Summarize the conversation", hint: "", kind: .command),
            SlashCommand(name: "login", description: "Sign in", hint: "", kind: .command),
            SlashCommand(name: "logout", description: "Sign out", hint: "", kind: .command),
        ]
        let controls = Beat.event(.controlsLoaded(ChatControls(
            models: [ModelOption(id: "haiku", name: "Haiku", resolved: "haiku", efforts: ["low"])], model: "haiku", effort: "low",
            commands: commands)))
        return CLIScript(start: [controls], turns: [[.startTurn, .wait(.release)] + Beat.answer("Done.") + [.finishTurn(.completed)]])
    }

    override func steps() -> [any Step] {
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let product = codex ? "Codex" : "Claude Code"
        let popup = Locator.id(StoryID.Composer.account)
        let part = { (part: StoryID.Part) in Locator.id(StoryID.Composer.account.part(part)) }
        let row = { (name: String) in Locator.id(StoryID.Composer.command(name)) }
        let accounts = ScriptedAccounts.shared
        let me = ["you@example.com", codex ? "ChatGPT Pro Lite · ChatGPT" : "Claude Max · Claude.ai"]
        let work = ["work@acme.dev", codex ? "ChatGPT Business · ChatGPT" : "Claude Team · Claude.ai · Acme Labs"]
        let workReply = codex ? ScriptedAccounts.codex(email: "work@acme.dev", plan: "business") : ScriptedAccounts.claude(
            email: "work@acme.dev", org: "Acme Labs", plan: "team")
        let meReply = codex ? ScriptedAccounts.codex() : ScriptedAccounts.claude()
        let host = codex ? "auth.openai.com" : "claude.com"
        let lines = { (what: String, _ want: [String]) in
            Expect(what, found: { $0.app.chat?.storyAccount.joined(separator: " | ") }) { $0.app.chat?.storyAccount == want }
        }
        let calls = { (what: String, _ check: @escaping @MainActor ([ScriptedAccounts.Call]) -> Bool) in
            Expect(what, found: { _ in "\(accounts.log)" }) { _ in check(accounts.log) }
        }
        let open: [any Step] = [Press(.id(StoryID.Composer.slash)), Press(row("account")), WaitForElement(popup)]
        let relaunches = { (story: StoryContext) in try story.scriptedBackend().log.filter { $0 == .relaunch }.count }
        let methods = codex ? AccountMethods.codexMenu : AccountMethods.claudeMenu
        let second = codex ? "Sign in with Device Code" : "Anthropic Console account/Create an API key (legacy)"
        let reason = codex ? "Login cancelled." : "the sign-in page was closed."

        var steps: [any Step] = [UseScript(Self.script(provider), for: provider), OpenFolder(), StartChat(), WaitForFocus(.id(StoryID.Composer.field))]
        steps += [
            Press(.id(StoryID.Composer.slash)),
            WaitForElement(row("compact")),
            WaitForElement(row("account")),
            ExpectElement(row("login"), .absent),
            ExpectElement(row("logout"), .absent),
            Expect("Usage, Account, then the CLI's commands, top to bottom") { _ in
                let frames = ["usage", "account", "compact"].compactMap { StoryRegistry.entry(StoryID.Composer.command($0).raw)?.frame }
                return frames.count == 3 && zip(frames, frames.dropFirst()).allSatisfy { $0.minY >= $1.maxY - 0.5 }
            },
            Snapshot("account-menu"),
            Press(row("account")),
            WaitForElement(popup),
            ExpectElement(row("compact"), .absent),
            Expect("no chip and the “/” gone") { $0.app.chat?.command == nil && $0.app.chat?.draft == "" },
            lines("the account and one row of buttons", me),
            ExpectElement(part(.switch)),
            ExpectElement(part(.signOut)),
            calls("the status read") { $0.contains(.status(provider)) },
            FadesEnd(),
            Snapshot("account-signed-in"),
        ]
        steps += [
            Press(part(.switch)),
            lines("waiting for the browser", me + ["Waiting for the browser…"]),
            Expect("no chat at work: nothing to say about stopping", found: { $0.app.chat?.storyAccountCaption }) {
                $0.app.chat?.storyAccountCaption == nil
            },
            calls("the sign-in page opened, by the account's method") { log in
                log.contains(.opened(host)) && log.contains(.signIn(provider, codex ? "type=chatgpt" : "loginWithClaudeAi=true"))
            },
            FadesEnd(),
            Snapshot("account-switching"),
            Press(part(.copy)),
            Expect("the link copied") { _ in
                NSPasteboard(name: StoryHost.board).string(forType: .string)?.hasPrefix("https://\(host)/") == true
            },
            Press(part(.cancel)),
            lines("cancelled: the old account, at rest", me),
            calls("the sign-in stopped") { $0.contains(.cancel(provider)) },
            ExpectElement(part(.switch)),
        ]
        steps += [
            Press(part(.switch)),
            Expect("a sign-in waits for the browser") { _ in accounts.isWaiting(provider) },
            Expect("the browser finishes as work@acme.dev") { _ in
                accounts.finish(provider, as: workReply)
                return true
            },
            lines("switched, the new account above", work + ["Switched accounts."]),
            Expect("the chat's CLI started again", found: { try? "\(relaunches($0)) relaunches" }) { try relaunches($0) == 1 },
            FadesEnd(),
            Snapshot("account-switched"),
            Key(.escape),
            ExpectElement(popup, .absent),
        ]
        steps += open + [
            lines("at rest on the new account", work),
            Press(part(.switch)),
            Expect("a sign-in waits for the browser") { _ in accounts.isWaiting(provider) },
            Expect("the browser continues as work@acme.dev") { _ in
                accounts.finish(provider, as: workReply)
                return true
            },
            lines("still the same account", work + ["Still the same account."]),
            Expect("no new start for the chat") { try relaunches($0) == 1 },
            Key(.escape),
            ExpectElement(popup, .absent),
        ]
        steps += [
            Send("Work on it"),
            Expect("the chat working") { try $0.activeChat().isRunning },
        ]
        steps += open + [
            Press(part(.switch)),
            Expect("what a switch stops", found: { $0.app.chat?.storyAccountCaption }) {
                $0.app.chat?.storyAccountCaption == "Stops 1 working chat."
            },
            Press(part(.cancel)),
            lines("cancelled: at rest", work),
            Expect("still working") { try $0.activeChat().isRunning },
            Press(part(.signOut)),
            WaitForElement(part(.allow)),
            Press(part(.allow)),
            lines("the quick Yes ignored", work + ["Sign out of \(product)?"]),
            Expect("what it reaches, and the chat it stops", found: { $0.app.chat?.storyAccountCaption }) {
                $0.app.chat?.storyAccountCaption == "Also signs out Terminal and VS Code on this Mac. Stops 1 working chat."
            },
            FadesEnd(),
            Snapshot("account-sign-out"),
            Press(part(.cancel)),
            lines("No: back at rest", work),
            Press(part(.signOut)),
            WaitForElement(part(.allow)),
            Key(.escape),
            lines("Esc: back at rest", work),
            ExpectElement(popup),
            Press(part(.signOut)),
            WaitForElement(part(.allow)),
            Key(.returnKey),
            ExpectElement(popup, .absent),
            calls("nothing signed out") { !$0.contains(.signOut(provider)) },
        ]
        steps += open + [
            Press(part(.signOut)),
            WaitForElement(part(.allow)),
            Expect("a double click's time gone by", timeout: .seconds(6)) { $0.app.chat?.storyAccountConfirmable == true },
            Press(part(.allow)),
            lines("signed out: one row", ["\(product) is signed out."]),
            calls("signed out") { $0.contains(.signOut(provider)) },
            Expect("the working chat stopped") { try $0.scriptedBackend().log.contains(.interrupt) },
            Expect("its CLI started again once its turn ended") { try relaunches($0) == 2 },
            ExpectElement(part(.signIn)),
            FadesEnd(),
            Snapshot("account-signed-out"),
        ]
        steps += [
            Press(part(.method)),
            Expect("the methods", found: { $0.app.chat?.storyAccountMenu?.joined(separator: " | ") }) {
                $0.app.chat?.storyAccountMenu == methods
            },
            Expect("the next sign-in starts as the method does") { _ in
                if codex { accounts.start[provider] = .deviceCode("K7QM-4XWD") }
                return true
            },
        ] + AccountMethods.press(second)
        if codex {
            steps += [
                lines("the code to enter", ["Enter K7QM-4XWD"]),
                calls("the device code asked for, its page opened") {
                    $0.contains(.signIn(provider, "type=chatgptDeviceCode")) && $0.contains(.opened("auth.openai.com"))
                },
                FadesEnd(),
                Snapshot("account-device-code"),
            ]
        } else {
            steps += [
                lines("waiting for the browser", ["Waiting for the browser…"]),
                calls("the Console sign-in asked for") { $0.contains(.signIn(provider, "loginWithClaudeAi=false")) },
            ]
        }
        steps += [
            Expect("the sign-in fails") { _ in
                accounts.fail(provider, reason)
                return true
            },
            lines("the CLI's reason", ["Couldn't sign in: \(reason)"]),
            ExpectElement(part(.signIn)),
            FadesEnd(),
            Snapshot("account-failed"),
            Press(part(.method)),
            Expect("the method last run checked", found: { $0.app.chat?.storyAccountMenu?.joined(separator: " | ") }) {
                $0.app.chat?.storyAccountMenu?.contains("✓ " + second) == true
            },
            Key(.escape),
            ExpectElement(popup),
            Press(part(.signIn)),
            Expect("a sign-in waits") { _ in accounts.isWaiting(provider) },
            Expect("the browser finishes") { _ in
                accounts.finish(provider, as: meReply)
                return true
            },
            lines("signed in", me + ["Signed in."]),
            Key(.escape),
            ExpectElement(popup, .absent),
            WaitForFocus(.id(StoryID.Composer.field)),
        ]
        return steps
    }
}

final class SignInFromFailure: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript {
        CLIScript(turns: [[.startTurn, .finishTurn(.authFailed("Not logged in · Please run /login"))]])
    }

    override func steps() -> [any Step] {
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let product = codex ? "Codex" : "Claude Code"
        let accounts = ScriptedAccounts.shared
        let signIn = Locator("the notice's Sign in") { app in
            app.chat?.storySignInNoticeTurn.map { .success(StoryID.Transcript.signIn($0).part(.signIn)) }
                ?? .failure(LocatorMiss("no sign-in notice", pending: true))
        }
        return [
            Expect("the CLI signed out") { _ in
                accounts.status[provider] = codex ? ["account": nil, "requiresOpenaiAuth": true] : ["loggedIn": false, "authMethod": "none"]
                return true
            },
        ] + super.steps() + [
            Send("Make the retry wait for the token refresh"),
            TurnFinished(1),
            Expect("the notice in Kore's words", found: { $0.app.chat?.storySignInNotice }) {
                $0.app.chat?.storySignInNotice == "\(product) is signed out."
            },
            WaitForElement(signIn),
            FadesEnd(),
            Snapshot("account-auth-failure"),
            Press(signIn),
            WaitForElement(.id(StoryID.Composer.account)),
            Expect("the sign-in under way, its page opened", found: { $0.app.chat?.storyAccount.joined(separator: " | ") }) { story in
                story.app.chat?.storyAccount == ["Waiting for the browser…"] && accounts.log.contains(.opened(codex ? "auth.openai.com" : "claude.com"))
            },
            FadesEnd(),
            Snapshot("account-from-failure"),
            Press(.id(StoryID.Composer.account.part(.cancel))),
            Expect("cancelled: the signed-out row") { $0.app.chat?.storyAccount == ["\(product) is signed out."] },
        ]
    }
}

final class LapsedLoginSignIn: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    static let revoked = "Your access token could not be refreshed because your refresh token was revoked. Please log out and sign in again."

    static func script(_ provider: String) -> CLIScript {
        let commands = [SlashCommand(name: "compact", description: "Summarize the conversation", hint: "", kind: .command)]
        let controls = Beat.event(.controlsLoaded(ChatControls(
            models: [ModelOption(id: "haiku", name: "Haiku", resolved: "haiku", efforts: ["low"])], model: "haiku", effort: "low",
            commands: commands)))
        let usage: UsageAnswer = provider == "codex" ? .fails(revoked) : .claude(
            account: ["tokenSource": "none", "apiProvider": "firstParty"],
            usage: ["subscription_type": nil, "rate_limits_available": false, "rate_limits": nil, "behaviors": nil])
        return CLIScript(start: [controls], usage: usage)
    }

    override func steps() -> [any Step] {
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let product = codex ? "Codex" : "Claude Code"
        let accounts = ScriptedAccounts.shared
        let usage = Locator.id(StoryID.Composer.usage)
        let signIn = Locator.id(StoryID.Composer.usage.part(.signIn))
        let account = Locator.id(StoryID.Composer.account)
        return [
            UseScript(Self.script(provider), for: provider),
            Expect("the CLI's login lapsed") { _ in
                if codex {
                    accounts.statusFails[provider] = Self.revoked
                } else {
                    accounts.status[provider] = ["loggedIn": false, "authMethod": "none"]
                }
                return true
            },
            OpenFolder(), StartChat(), WaitForFocus(.id(StoryID.Composer.field)),
            Press(.id(StoryID.Composer.slash)),
            Press(.id(StoryID.Composer.command("usage"))),
            WaitForElement(usage),
            WaitForElement(signIn),
            Expect("one line, in Kore's words, and no limits", found: { $0.app.chat?.storyUsageSignedOut }) {
                $0.app.chat?.storyUsageSignedOut == "\(product) is signed out." && $0.app.chat?.storyUsage == []
            },
            FadesEnd(),
            Snapshot("usage-signed-out"),
            Press(signIn),
            WaitForElement(account),
            ExpectElement(usage, .absent),
            Expect("the sign-in under way, its page opened", found: { $0.app.chat?.storyAccount.joined(separator: " | ") }) { story in
                story.app.chat?.storyAccount == ["Waiting for the browser…"]
                    && accounts.log.contains(.signIn(provider, codex ? "type=chatgpt" : "loginWithClaudeAi=true"))
                    && accounts.log.contains(.opened(codex ? "auth.openai.com" : "claude.com"))
            },
            Press(.id(StoryID.Composer.account.part(.cancel))),
            Expect("cancelled: Account's row says the same", found: { $0.app.chat?.storyAccount.joined(separator: " | ") }) {
                $0.app.chat?.storyAccount == ["\(product) is signed out."]
            },
            ExpectElement(.id(StoryID.Composer.account.part(.signIn))),
            FadesEnd(),
            Snapshot("account-lapsed"),
        ]
    }
}

final class AccountChangeNewChat: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Hi."), CLIScript.reply("Still here.")]) }

    override func steps() -> [any Step] {
        let codex = variant == .codex
        let provider = codex ? "codex" : "claude"
        let accounts = ScriptedAccounts.shared
        let popup = Locator.id(StoryID.Composer.account)
        let work = codex ? ScriptedAccounts.codex(email: "work@acme.dev", plan: "business") : ScriptedAccounts.claude(
            email: "work@acme.dev", org: "Acme Labs", plan: "team")
        let relaunches = { (story: StoryContext) in try story.scriptedBackend().log.filter { $0 == .relaunch }.count }
        let sends = { (story: StoryContext) in
            try story.scriptedBackend().log.filter { if case .send = $0 { true } else { false } }.count
        }
        return super.steps() + [
            WaitForFocus(.id(StoryID.Composer.field)),
            Press(.id(StoryID.Composer.slash)),
            Press(.id(StoryID.Composer.command("account"))),
            WaitForElement(popup),
            Press(.id(StoryID.Composer.account.part(.switch))),
            Expect("a sign-in waits for the browser") { _ in accounts.isWaiting(provider) },
            Expect("the browser finishes as work@acme.dev") { _ in
                accounts.finish(provider, as: work)
                return true
            },
            Expect("the new chat's CLI started again before its first turn", found: { try? "\(relaunches($0)) relaunches" }) {
                try relaunches($0) == 1 && sends($0) == 0
            },
            Key(.escape),
            ExpectElement(popup, .absent),
            Send("hey"),
            TurnFinished(1),
            Expect.rows("the answer, and no error") { rows in
                rows.last?.kind == "assistant" && rows.last?.text == "Hi." && !rows.contains { $0.isError }
            },
            Send("and again"),
            TurnFinished(2),
            Expect.rows("nothing about compacting") { !$0.contains { $0.text.localizedCaseInsensitiveContains("compact") } },
            Expect("each message sent once, and no start again", found: { try? "\(relaunches($0)) relaunches, \(sends($0)) sends" }) {
                try relaunches($0) == 1 && sends($0) == 2
            },
        ]
    }
}

private struct FadesEnd: Step {
    var label: String { "Wait for the fades to end" }

    func run(_ story: StoryContext) async throws {
        let end = ContinuousClock.now + .milliseconds(400)
        try await story.until("the fades to end") { ContinuousClock.now >= end }
    }
}
