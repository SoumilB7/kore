import Foundation
import KoreTrust

package protocol ServiceApprover: Sendable {
    var publicKey: Data { get }
    func sign(_ message: Data, reason: String) throws -> Data
}

extension SoftwareIdentity: ServiceApprover {
    package func sign(_ message: Data, reason: String) throws -> Data { try sign(message) }
}

#if canImport(CryptoKit) && os(macOS)
import CryptoKit
import LocalAuthentication
import Security

// Use a kept approval key only if its access rule is exactly the one Kore makes; refuse any other rule.
package struct EnclaveApprovalKey: ServiceApprover {
    package static let account = "service-approval"

    package let blob: Data
    package let publicKey: Data

    package enum Failure: Error, CustomStringConvertible {
        case noEnclave(String)
        case notGated
        case unreadable
        package var description: String {
            switch self {
            case .noEnclave(let why): "This Mac can't make a key that needs you to sign (\(why))."
            case .notGated: "Kore's service-approval key doesn't need your Touch ID or the Mac's password to sign: it isn't one Kore made."
            case .unreadable: "Kore can't read what its service-approval key needs to sign: it isn't used."
            }
        }
    }

    package static func make() throws -> EnclaveApprovalKey {
        guard SecureEnclave.isAvailable else { throw Failure.noEnclave("no Secure Enclave") }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error)
        else { throw Failure.noEnclave(error.map { "\($0.takeRetainedValue())" } ?? "access control") }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        return EnclaveApprovalKey(blob: key.dataRepresentation, publicKey: key.publicKey.derRepresentation)
    }

    package init(blob: Data) throws {
        let quiet = LAContext()
        quiet.interactionNotAllowed = true
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: quiet)
        self.blob = blob
        publicKey = key.publicKey.derRepresentation
        if (try? key.signature(for: Data(Self.account.utf8))) != nil { throw Failure.notGated }
        guard let rule = Self.rule(of: blob), let kore = Self.koreRule else { throw Failure.unreadable }
        guard rule == kore else { throw Failure.notGated }
    }

    package static func rule(of blob: Data) -> String? {
        let quiet = LAContext()
        quiet.interactionNotAllowed = true
        let query: [String: Any] = [kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave, tokenObject: blob, kSecUseAuthenticationContext as String: quiet]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data() as CFData, query as CFDictionary, &error),
            let read = SecKeyCopyAttributes(key) as? [String: Any], let rule = read[kSecAttrAccessControl as String]
        else { return nil }
        let text = String(describing: rule)
        return text.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "", options: .regularExpression)
    }

    private static let tokenObject = "toid"

    static let koreRule: String? = (try? make()).flatMap { rule(of: $0.blob) }

    private init(blob: Data, publicKey: Data) {
        (self.blob, self.publicKey) = (blob, publicKey)
    }

    package func sign(_ message: Data, reason: String) throws -> Data {
        let context = LAContext()
        context.localizedReason = reason
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: context)
        return try key.signature(for: message).derRepresentation
    }

    package static func loadOrCreate(_ secrets: any NetSecrets) throws -> EnclaveApprovalKey {
        if let blob = try secrets.read(account) { return try EnclaveApprovalKey(blob: blob) }
        let made = try make()
        try secrets.write(made.blob, account)
        return made
    }
}
#endif
