import Foundation
import KoreCore
@testable import src
import Testing

@testable import KoreUI

/// A lapsed login in Kore's popups: Account's read and Usage's read show the CLI signed out
/// (one line, with Sign in), never the CLI's sentence; any other failure is one short line.
@Suite("Lapsed login")
@MainActor
struct LapsedLoginTests {
    static let revoked = "Your access token could not be refreshed because your refresh token was revoked. Please log out and sign in again."

    static func store(_ provider: String, failing error: any Error & Sendable) -> AccountStore {
        let calls = AccountCalls(
            status: { throw error }, signIn: { _, _ in SignInHandle(url: nil, wait: { nil }, cancel: {}) }, useKey: { _ in nil },
            signOut: {})
        return AccountStore(calls: { _ in
            AccountOps(methods: provider == "codex" ? SignInMethod.codex : SignInMethod.claude, parse: { _ in .signedOut }, calls: calls,
                loginFile: { _ in URL(fileURLWithPath: "/dev/null") }, stamp: nil)
        })
    }

    @Test func codexsRevokedLoginReadsSignedOutInAccount() async {
        let store = Self.store("codex", failing: CodexAppServer.Failure.rpc(code: -32603, message: Self.revoked))
        await store.refresh("codex")
        #expect(store.status("codex") == .signedOut)
        #expect(AccountText.signedOut("Codex") == "Codex is signed out.")
    }

    @Test func claudesRefusedTokenReadsSignedOutInAccount() async {
        let store = Self.store("claude", failing: ClaudeSession.Failure.controlError("OAuth token has been revoked · Please run /login"))
        await store.refresh("claude")
        #expect(store.status("claude") == .signedOut)
    }

    /// Any other failure: one line, the CLI's first sentence, short, never JSON.
    @Test func otherFailuresAreOneShortLine() async {
        let store = Self.store(
            "codex",
            failing: CodexAppServer.Failure.rpc(code: -32603, message: "Codex couldn't reach its server. It will try again later, or restart it."))
        await store.refresh("codex")
        #expect(store.status("codex") == .unreadable("Codex couldn't reach its server."))
        let long = String(repeating: "word ", count: 40) + "end."
        let short = AccountReason.short(long)
        #expect(short.count <= AccountReason.longest && short.hasSuffix("…"))
        #expect(AccountReason.of(CodexAppServer.Failure.rpc(code: 0, message: #"{"error":{"message":"Bad thing. More."}}"#)) == "Bad thing.")
    }

    /// The Usage popup's read failing with a lapsed login (a box's CLI's, say) shows signed out.
    @Test(arguments: ["codex", "claude"]) func usageShowsALapsedLoginSignedOut(_ provider: String) async throws {
        let state = UsageState()
        let error: any Error = provider == "codex"
            ? CodexAppServer.Failure.rpc(code: -32603, message: Self.revoked)
            : ClaudeSession.Failure.controlError("Not logged in · Please run /login")
        state.open(provider: "test-\(UUID())", read: { throw error }, useReset: { _, _ in .reset })
        for _ in 0..<100 where state.status == .loading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(state.reading?.account.access == .signedOut)
        #expect(state.status == .fresh)
        state.close()
    }
}
