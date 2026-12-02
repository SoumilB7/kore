import Foundation
import Testing

@testable import KoreCore

/// A lapsed login (Codex's refresh refused, Claude's login dropped) reads as a signed-out CLI,
/// from each CLI's recorded answers (`Tests/Fixtures/usage/*-signed-out.json`); anything else
/// stays what it was.
@Suite("Login lapse")
struct LoginLapseTests {
    static func codex(_ key: String) throws -> CodexAppServer.Failure {
        let json = try PlanUsageTests.fixture("codex-signed-out")[key]
        return .rpc(code: json?["code"]?.int ?? 0, message: json?["message"]?.string ?? "")
    }

    static let account: JSONValue = ["account": ["type": "chatgpt", "email": "you@example.com", "planType": "pro"], "requiresOpenaiAuth": true]

    @Test func codexsRevokedRefreshIsSignedOut() throws {
        let revoked = try Self.codex("accountError")
        #expect(LoginLapse.of(revoked))
        let reading = try PlanUsage.codex(account: .failure(revoked), rateLimits: .failure(revoked), log: PlanSnapshotLog(url: nil))
        #expect(reading.account.access == .signedOut && reading.limits == nil && reading.reason == nil)
        // Every refresh failure Codex can say.
        let messages = try PlanUsageTests.fixture("codex-signed-out")["refreshMessages"]?.array?.compactMap(\.string) ?? []
        #expect(messages.count == 5)
        #expect(messages.allSatisfy { LoginLapse.of(CodexAppServer.Failure.rpc(code: -32603, message: $0)) })
    }

    @Test func codexsRefusedTokenOnTheLimitsIsSignedOut() throws {
        let refused = try Self.codex("rateLimitsError")
        #expect(LoginLapse.of(refused))
        let reading = try PlanUsage.codex(account: .success(Self.account), rateLimits: .failure(refused), log: PlanSnapshotLog(url: nil))
        #expect(reading.account.access == .signedOut && reading.limits == nil)
    }

    @Test func otherCodexFailuresKeepTheirReason() throws {
        let other = CodexAppServer.Failure.rpc(code: -32603, message: "failed to fetch codex rate limits: request timed out")
        #expect(!LoginLapse.of(other))
        let reading = try PlanUsage.codex(account: .success(Self.account), rateLimits: .failure(other), log: PlanSnapshotLog(url: nil))
        #expect(reading.account.access == .plan && reading.account.email == "you@example.com")
        #expect(reading.reason?.contains("timed out") == true)
        // An account read that fails otherwise still fails.
        #expect(throws: CodexAppServer.Failure.self) {
            try PlanUsage.codex(account: .failure(CodexAppServer.Failure.notRunning), rateLimits: .failure(other), log: PlanSnapshotLog(url: nil))
        }
    }

    @Test func claudesDroppedLoginIsSignedOut() throws {
        let reading = try PlanUsageTests.recorded("claude-signed-out")
        #expect(reading.account.access == .signedOut && reading.limits == nil)
        #expect(try LoginLapse.claudeAccount(PlanUsageTests.fixture("claude-signed-out")["account"]))
        // Its control error for a refused token, as the CLI words it.
        #expect(LoginLapse.of(ClaudeSession.Failure.controlError("OAuth token has expired · Please run /login")))
        #expect(LoginLapse.of(ClaudeSession.Failure.controlError(#"API Error: 401 {"type":"error","error":{"type":"authentication_error"}}"#)))
        #expect(!LoginLapse.of(ClaudeSession.Failure.controlError("Request timed out")))
    }

    /// A key or a cloud platform has no token either, and is billed per token, never signed out.
    @Test func claudesKeysAndPlatformsAreNotSignedOut() {
        let noLimits: JSONValue = ["rate_limits_available": false, "rate_limits": nil]
        for account: JSONValue in [
            ["tokenSource": "none", "apiKeySource": "ANTHROPIC_API_KEY", "apiProvider": "firstParty"],
            ["tokenSource": "none", "apiProvider": "bedrock"],
            ["tokenSource": "none", "email": "you@example.com", "apiProvider": "firstParty"],
        ] {
            #expect(!LoginLapse.claudeAccount(account))
            let reading = PlanReading.claude(account: account, usage: noLimits)
            guard case .perToken = reading.account.access else {
                Issue.record("\(account) read as \(reading.account.access)")
                continue
            }
        }
    }
}
