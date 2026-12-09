import Foundation

// Codex reports a lapsed login only as -32603 with its refresh text; Claude as tokenSource "none".
public enum LoginLapse {
    public static func of(_ error: any Error) -> Bool {
        switch error {
        case CodexAppServer.Failure.rpc(_, let message): said(message)
        case ClaudeSession.Failure.controlError(let text): said(text)
        default: said((error as? LocalizedError)?.errorDescription ?? String(describing: error))
        }
    }

    public static func said(_ text: String) -> Bool {
        let text = text.lowercased()
        if text.contains("access token could not be refreshed") { return true }
        if text.contains("refresh token"), ["revoked", "expired", "already used", "invalid"].contains(where: text.contains) { return true }
        if text.contains("401 unauthorized") || text.contains("\"status\": 401") || text.contains("authentication_error") { return true }
        return ["oauth token has expired", "oauth token has been revoked", "please run /login", "not logged in"].contains(where: text.contains)
    }

    static func claudeAccount(_ account: JSONValue?) -> Bool {
        guard let account, account["tokenSource"]?.string == "none" else { return false }
        let provider = account["apiProvider"]?.string
        guard provider == nil || provider == "firstParty" else { return false }
        let key = account["apiKeySource"]?.string
        guard key == nil || key == "none" else { return false }
        return !PlanReading.claudeSignedIn(account)
    }
}
