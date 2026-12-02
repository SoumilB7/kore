import Foundation

/// Whether a CLI's answer says its login lapsed (its token expired, revoked, or refused): the
/// CLI is signed out in all but name, and Kore shows it as signed out, with Sign in.
///
/// Claude says it in fields: once a refresh fails it drops its login, and `initialize` names no
/// one (`tokenSource: "none"`, no key, no email). Codex says it only in words: `account/read`
/// fails with JSON-RPC's generic -32603 and one of its fixed refresh messages ("Your access
/// token could not be refreshed …", in its binary since 0.1xx), and a refused token on
/// `account/rateLimits/read` is the same code with the HTTP 401 in the text.
public enum LoginLapse {
    public static func of(_ error: any Error) -> Bool {
        switch error {
        case CodexAppServer.Failure.rpc(_, let message): said(message)
        case ClaudeSession.Failure.controlError(let text): said(text)
        default: said((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    /// The CLIs' own words for a lapsed or refused login.
    public static func said(_ text: String) -> Bool {
        let text = text.lowercased()
        if text.contains("access token could not be refreshed") { return true }
        if text.contains("refresh token"), ["revoked", "expired", "already used", "invalid"].contains(where: text.contains) { return true }
        if text.contains("401 unauthorized") || text.contains("\"status\": 401") || text.contains("authentication_error") { return true }
        return ["oauth token has expired", "oauth token has been revoked", "please run /login", "not logged in"].contains(where: text.contains)
    }

    /// Whether Claude's `initialize` account is a CLI with no login: first-party, no token, no
    /// key, no one named. A key, a cloud platform or a named account is never it.
    public static func claudeAccount(_ account: JSONValue?) -> Bool {
        guard let account, account["tokenSource"]?.string == "none" else { return false }
        let provider = account["apiProvider"]?.string
        guard provider == nil || provider == "firstParty" else { return false }
        let key = account["apiKeySource"]?.string
        guard key == nil || key == "none" else { return false }
        return !PlanReading.claudeSignedIn(account)
    }
}
