import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Refresh tokens are single-use: a login held in two places logs out whichever refreshes second.
public enum LoginMove {
    public enum Failure: Error, Equatable, Sendable {
        case busy
        case inUse(Int)
        case notThere
        case alreadyThere
        case keychainDenied
        case unreachable
        case tooOld
        case sentWrong
        case notSignedIn
        case notALogin
        case occupied
        case changedMeanwhile
        case failed(String)
        case refused(String)
    }

    public enum Pending: Equatable, Sendable, Codable {
        case commitImport(moveId: String)
        case abortImport(moveId: String)
        case commitExport(moveId: String)
        case abortExport(moveId: String)
    }

    public struct Outcome: Equatable, Sendable {
        public var failure: Failure?
        public var pending: Pending?
        public var signedIn: Bool?
        public var moved: Bool { failure == nil }

        public static func moved(pending: Pending? = nil, signedIn: Bool? = nil) -> Outcome { Outcome(failure: nil, pending: pending, signedIn: signedIn) }
        public static func failed(_ failure: Failure, pending: Pending? = nil) -> Outcome { Outcome(failure: failure, pending: pending) }
    }

    public protocol Local: Sendable {
        func lock() async -> Bool
        func unlock() async
        func chatsUsing() async -> Int
        func read() async throws -> Data?
        func write(_ data: Data) async throws
        func signedIn() async -> Bool
        func delete() async throws
    }

    public protocol Remote: Sendable {
        func prepareImport(moveId: String, data: Data, sha: String) async throws
        func commitImport(moveId: String) async throws -> Bool?
        func abortImport(moveId: String) async throws
        func prepareExport(moveId: String) async throws -> (data: Data, sha: String)
        func commitExport(moveId: String) async throws
        func abortExport(moveId: String) async throws
    }

    public static func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    public static func newID() -> String { UUID().uuidString.lowercased() }

    public static func out(_ local: some Local, to remote: some Remote, cli: String, moveId: String = newID()) async -> Outcome {
        guard await local.lock() else { return .failed(.busy) }
        let outcome = await outLocked(local, remote, cli, moveId)
        await local.unlock()
        return outcome
    }

    private static func outLocked(_ local: some Local, _ remote: some Remote, _ cli: String, _ moveId: String) async -> Outcome {
        let using = await local.chatsUsing()
        guard using == 0 else { return .failed(.inUse(using)) }
        let data: Data
        do {
            guard let read = try await local.read() else { return .failed(.notThere) }
            data = read
        } catch { return .failed(failure(error)) }
        guard LoginCredential.complete(data, cli: cli) else { return .failed(.notALogin) }
        let sent = sha(data)
        do {
            try await remote.prepareImport(moveId: moveId, data: data, sha: sent)
        } catch {
            return .failed(failure(error), pending: await abortImport(remote, moveId))
        }
        do {
            guard let again = try await local.read(), sha(again) == sent else {
                return .failed(.changedMeanwhile, pending: await abortImport(remote, moveId))
            }
        } catch {
            return .failed(failure(error), pending: await abortImport(remote, moveId))
        }
        do {
            try await local.delete()
        } catch {
            return .failed(failure(error), pending: await abortImport(remote, moveId))
        }
        do {
            return .moved(signedIn: try await remote.commitImport(moveId: moveId))
        } catch {
            return .moved(pending: .commitImport(moveId: moveId))
        }
    }

    public static func back(_ local: some Local, from remote: some Remote, cli: String, moveId: String = newID()) async -> Outcome {
        guard await local.lock() else { return .failed(.busy) }
        let outcome = await backLocked(local, remote, cli, moveId)
        await local.unlock()
        return outcome
    }

    private static func backLocked(_ local: some Local, _ remote: some Remote, _ cli: String, _ moveId: String) async -> Outcome {
        do {
            if try await local.read() != nil { return .failed(.alreadyThere) }
        } catch {
            return .failed(failure(error))
        }
        let got: (data: Data, sha: String)
        do {
            got = try await remote.prepareExport(moveId: moveId)
        } catch {
            return .failed(failure(error), pending: await abortExport(remote, moveId))
        }
        guard sha(got.data) == got.sha else { return .failed(.sentWrong, pending: await abortExport(remote, moveId)) }
        guard LoginCredential.complete(got.data, cli: cli) else { return .failed(.notALogin, pending: await abortExport(remote, moveId)) }
        do {
            try await local.write(got.data)
        } catch {
            try? await local.delete()
            return .failed(failure(error), pending: await abortExport(remote, moveId))
        }
        let written = try? await local.read()
        guard written.map(sha) == got.sha else {
            try? await local.delete()
            return .failed(.sentWrong, pending: await abortExport(remote, moveId))
        }
        do {
            try await remote.commitExport(moveId: moveId)
        } catch {
            return .moved(pending: .commitExport(moveId: moveId))
        }
        return .moved(signedIn: await local.signedIn())
    }

    private static func abortImport(_ remote: some Remote, _ moveId: String) async -> Pending? {
        do {
            try await remote.abortImport(moveId: moveId)
            return nil
        } catch { return .abortImport(moveId: moveId) }
    }

    private static func abortBoth(_ remote: some Remote, _ moveId: String) async -> Pending? {
        let staged = await abortImport(remote, moveId)
        let paused = await abortExport(remote, moveId)
        return staged ?? paused
    }

    private static func abortExport(_ remote: some Remote, _ moveId: String) async -> Pending? {
        do {
            try await remote.abortExport(moveId: moveId)
            return nil
        } catch { return .abortExport(moveId: moveId) }
    }

    public static func keepHere(_ local: some Local, _ remote: some Remote, cli: String, moveId: String = newID()) async -> Outcome {
        guard await local.lock() else { return .failed(.busy) }
        let outcome = await keepHereLocked(local, remote, cli, moveId)
        await local.unlock()
        return outcome
    }

    private static func keepHereLocked(_ local: some Local, _ remote: some Remote, _ cli: String, _ moveId: String) async -> Outcome {
        let mine: Data
        do {
            guard let read = try await local.read() else { return .failed(.notThere) }
            mine = read
        } catch { return .failed(failure(error)) }
        let theirs: (data: Data, sha: String)
        do {
            theirs = try await remote.prepareExport(moveId: moveId)
        } catch {
            return .failed(failure(error), pending: await abortExport(remote, moveId))
        }
        guard sha(theirs.data) == theirs.sha else { return .failed(.sentWrong, pending: await abortExport(remote, moveId)) }
        var wrote = false
        if (LoginCredential.freshness(theirs.data, cli: cli) ?? 0) > (LoginCredential.freshness(mine, cli: cli) ?? 0) {
            guard LoginCredential.complete(theirs.data, cli: cli) else { return .failed(.notALogin, pending: await abortExport(remote, moveId)) }
            do { try await local.write(theirs.data) } catch {
                try? await local.write(mine)
                return .failed(failure(error), pending: await abortExport(remote, moveId))
            }
            let written = try? await local.read()
            guard written.map(sha) == theirs.sha else {
                try? await local.write(mine)
                return .failed(.sentWrong, pending: await abortExport(remote, moveId))
            }
            wrote = true
        }
        do {
            try await remote.commitExport(moveId: moveId)
        } catch {
            return .moved(pending: .commitExport(moveId: moveId))
        }
        return .moved(signedIn: wrote ? await local.signedIn() : nil)
    }

    public static func keepThere(_ local: some Local, _ remote: some Remote, cli: String, moveId: String = newID()) async -> Outcome {
        guard await local.lock() else { return .failed(.busy) }
        let outcome = await keepThereLocked(local, remote, cli, moveId)
        await local.unlock()
        return outcome
    }

    private static func keepThereLocked(_ local: some Local, _ remote: some Remote, _ cli: String, _ moveId: String) async -> Outcome {
        let using = await local.chatsUsing()
        guard using == 0 else { return .failed(.inUse(using)) }
        let mine: Data
        do {
            guard let read = try await local.read() else { return .failed(.notThere) }
            mine = read
        } catch { return .failed(failure(error)) }
        let theirs: (data: Data, sha: String)
        do {
            theirs = try await remote.prepareExport(moveId: moveId)
        } catch {
            return .failed(failure(error), pending: await abortExport(remote, moveId))
        }
        var signedIn: Bool?
        if (LoginCredential.freshness(mine, cli: cli) ?? 0) > (LoginCredential.freshness(theirs.data, cli: cli) ?? 0) {
            guard LoginCredential.complete(mine, cli: cli) else { return .failed(.notALogin, pending: await abortExport(remote, moveId)) }
            do {
                try await remote.prepareImport(moveId: moveId, data: mine, sha: sha(mine))
            } catch {
                return .failed(failure(error), pending: await abortBoth(remote, moveId))
            }
            guard let again = try? await local.read(), sha(again) == sha(mine) else {
                return .failed(.changedMeanwhile, pending: await abortBoth(remote, moveId))
            }
            do { try await local.delete() } catch {
                return .failed(failure(error), pending: await abortBoth(remote, moveId))
            }
            do { signedIn = try await remote.commitImport(moveId: moveId) } catch { return .moved(pending: .commitImport(moveId: moveId)) }
        } else {
            do { try await local.delete() } catch {
                return .failed(failure(error), pending: await abortExport(remote, moveId))
            }
        }
        do {
            try await remote.abortExport(moveId: moveId)
            return .moved(signedIn: signedIn)
        } catch {
            return .moved(pending: .abortExport(moveId: moveId), signedIn: signedIn)
        }
    }

    public static func resend(_ pending: Pending, to remote: some Remote) async -> Bool {
        do {
            switch pending {
            case .commitImport(let id): _ = try await remote.commitImport(moveId: id)
            case .abortImport(let id): try await remote.abortImport(moveId: id)
            case .commitExport(let id): try await remote.commitExport(moveId: id)
            case .abortExport(let id): try await remote.abortExport(moveId: id)
            }
            return true
        } catch { return false }
    }

    static func failure(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        return .failed(error.localizedDescription)
    }
}

public enum LoginFingerprint {
    public static let length = 16

    public static func of(_ credential: Data, cli: String, key: Data) -> String? {
        guard let token = LoginCredential.refreshToken(credential, cli: cli), !token.isEmpty else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(token.utf8), using: SymmetricKey(data: key))
        return String(mac.map { String(format: "%02x", $0) }.joined().prefix(length))
    }
}

public struct LoginIdentity: Sendable, Equatable {
    public var email: String?
    public var account: String?

    public init(email: String?, account: String?) { (self.email, self.account) = (email, account) }

    public static func of(_ data: Data, cli: String) -> LoginIdentity {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return LoginIdentity(email: nil, account: nil) }
        if cli == "codex" {
            let tokens = object["tokens"] as? [String: Any]
            return LoginIdentity(email: (tokens?["id_token"] as? String).flatMap(claimedEmail), account: tokens?["account_id"] as? String)
        }
        let account = object["oauthAccount"] as? [String: Any]
        return LoginIdentity(email: account?["emailAddress"] as? String, account: account?["accountUuid"] as? String)
    }

    // A Codex team shares one account id: differing emails mean different logins.
    public func same(as other: LoginIdentity) -> Bool {
        let (mine, theirs) = (Self.plain(email), Self.plain(other.email))
        if let mine, let theirs, mine != theirs { return false }
        if let a = Self.plain(account), let b = Self.plain(other.account) { return a == b }
        guard let mine, let theirs else { return false }
        return mine == theirs
    }

    private static func claimedEmail(_ token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var body = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while body.count % 4 != 0 { body += "=" }
        let claims = Data(base64Encoded: body).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
        return claims?["email"] as? String
    }

    private static func plain(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespaces).lowercased(), !text.isEmpty else { return nil }
        return text
    }
}

public enum LoginCredential {
    public static func refreshToken(_ data: Data, cli: String) -> String? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if cli == "codex" { return (object["tokens"] as? [String: Any])?["refresh_token"] as? String }
        return (object["claudeAiOauth"] as? [String: Any])?["refreshToken"] as? String
    }

    public static func complete(_ data: Data, cli: String) -> Bool {
        guard let token = refreshToken(data, cli: cli), !token.isEmpty else { return false }
        if cli == "codex" { return true }
        return freshness(data, cli: cli) != nil
    }

    public static func freshness(_ data: Data, cli: String) -> Double? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        if cli == "codex" {
            guard let text = object["last_refresh"] as? String else { return nil }
            return ISO8601DateFormatter.lenient(text)?.timeIntervalSince1970
        }
        return ((object["claudeAiOauth"] as? [String: Any])?["expiresAt"] as? NSNumber)?.doubleValue
    }
}

extension ISO8601DateFormatter {
    static func lenient(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}
