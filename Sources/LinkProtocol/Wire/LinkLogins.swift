import Foundation
import KoreCore
import src

package struct LoginMoveResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var data: String?
    package var sha: String?
    package var login: String?
    package var prints: [LoginPrint]?
    package var signedIn: Bool?

    package init(
        id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, data: String? = nil, sha: String? = nil, login: String? = nil,
        prints: [LoginPrint]? = nil, signedIn: Bool? = nil
    ) {
        (self.id, self.ok, self.code, self.message) = (id, ok, code, message)
        (self.data, self.sha, self.login, self.prints, self.signedIn) = (data, sha, login, prints, signedIn)
    }

    package static func refused(_ id: String, _ code: ResultCode, _ message: String) -> LoginMoveResult {
        LoginMoveResult(id: id, ok: false, code: code, message: message)
    }
}

package struct LoginPrint: Codable, Sendable, Equatable {
    package var cli: String
    package var login: String
    package var email: String?
    package var fingerprint: String
    package var account: String?

    package init(cli: String, login: String, email: String?, fingerprint: String, account: String? = nil) {
        (self.cli, self.login, self.email, self.fingerprint, self.account) = (cli, login, email, fingerprint, account)
    }

    package var identity: LoginIdentity { LoginIdentity(email: email, account: account) }
}

package enum LinkLogins {
    package static let cap = "loginMove"
    package static let maxBytes = 64 * 1024
    package static let clis: Set<String> = ["claude", "codex"]

    package static let ownerOnly = "Only the owner's Mac moves a login, over KoreNet."

    package static func name(forEmail email: String?) -> String {
        let local = (email ?? "").split(separator: "@").first.map(String.init) ?? ""
        let plain = local.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-" }
        let trimmed = String(plain.trimmingCharacters(in: CharacterSet(charactersIn: ".-_")).prefix(40))
        return trimmed.isEmpty || trimmed == LinkAccount.main ? "moved" : trimmed
    }

    package static func check(_ kind: ControlKind, _ args: ControlArgs) -> LinkPolicy.Verdict {
        guard let cli = args.provider, clis.contains(cli) else { return .deny(.invalid, "Name the CLI.") }
        if kind == .accountFingerprints {
            guard let key = args.key.flatMap({ Data(base64Encoded: $0) }), key.count >= 32 else { return .deny(.invalid, "A key of 32 bytes or more.") }
            return .allow
        }
        guard let phase = args.phase.flatMap(MovePhase.init(rawValue:)), LinkMoves.plainMoveID(args.moveId) else {
            return .deny(.invalid, "Name the move and the phase.")
        }
        if let login = args.login, !LinkPolicy.plainID(login) { return .deny(.invalid, "That isn't a login's name.") }
        if let host = args.host, host.count > 100 || host.contains(where: \.isNewline) { return .deny(.invalid, "A name is one line.") }
        switch (kind, phase) {
        case (.accountImport, .prepare):
            guard let data = args.data, let bytes = Data(base64Encoded: data), !bytes.isEmpty, bytes.count <= maxBytes else {
                return .deny(.invalid, "The login's bytes, up to 64 KB.")
            }
            guard let sha = args.sha, sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return .deny(.invalid, "The login's sha256.") }
            if let text = args.text, text.utf8.count > maxBytes { return .deny(.invalid, "The account's file is too big.") }
            return .allow
        case (.accountExport, .prepare):
            return args.login == nil ? .deny(.invalid, "Name the login.") : .allow
        default:
            return .allow
        }
    }
}
