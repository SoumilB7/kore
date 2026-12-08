import Foundation
import KoreTrust

/// What signs a service's approval on this Mac (the owner, 2026-12-06: "Touch ID on each Allow"):
/// never the Mac's identity key, nor its file key mid-handover.
package protocol ServiceApprover: Sendable {
    /// SubjectPublicKeyInfo DER.
    var publicKey: Data { get }
    /// DER ECDSA over `message`, once the owner says so (`reason` is what the prompt says).
    func sign(_ message: Data, reason: String) throws -> Data
}

/// A software approver (tests).
extension SoftwareIdentity: ServiceApprover {
    package func sign(_ message: Data, reason: String) throws -> Data { try sign(message) }
}

#if canImport(CryptoKit) && os(macOS)
import CryptoKit
import LocalAuthentication
import Security

/// This Mac's service-approval key: a P-256 key in the Secure Enclave made with user presence
/// (an access rule of `.userPresence`: Touch ID, or the Mac's password), so every signature needs
/// the owner at the Mac, whoever asks for it. What's kept is CryptoKit's encrypted blob in Kore's
/// secrets folder (0600): no Keychain item. It signs service approvals and nothing else.
/// A kept key is used only when its signing rule is exactly the one Kore makes (`rule(of:)`):
/// one made with no rule, an app password, or presence or a password, is refused.
/// Security calls here, and only here (the owner, 2026-12-07: "Allow, full check"; listed in
/// NoKeychainTests): the access rule made in memory, and a key's rule read in memory. No
/// Keychain item, no access group.
package struct EnclaveApprovalKey: ServiceApprover {
    package static let account = "service-approval"

    package let blob: Data
    package let publicKey: Data

    package enum Failure: Error, CustomStringConvertible {
        case noEnclave(String)
        /// The kept key signs without the owner, or by another rule than Touch ID or the Mac's
        /// password: not one Kore made.
        case notGated
        /// The kept key's rule can't be read: not used.
        case unreadable
        package var description: String {
            switch self {
            case .noEnclave(let why): "This Mac can't make a key that needs you to sign (\(why))."
            case .notGated: "Kore's service-approval key doesn't need your Touch ID or the Mac's password to sign: it isn't one Kore made."
            case .unreadable: "Kore can't read what its service-approval key needs to sign: it isn't used."
            }
        }
    }

    /// A new key; nothing asked of the owner until it signs.
    package static func make() throws -> EnclaveApprovalKey {
        guard SecureEnclave.isAvailable else { throw Failure.noEnclave("no Secure Enclave") }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(kCFAllocatorDefault, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error)
        else { throw Failure.noEnclave(error.map { "\($0.takeRetainedValue())" } ?? "access control") }
        let key = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        return EnclaveApprovalKey(blob: key.dataRepresentation, publicKey: key.publicKey.derRepresentation)
    }

    /// The kept key: an enclave key of this Mac's that needs the owner for each signature.
    package init(blob: Data) throws {
        let quiet = LAContext()
        quiet.interactionNotAllowed = true
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: quiet)
        self.blob = blob
        publicKey = key.publicKey.derRepresentation
        // A key that signs with no one there isn't Kore's: a gated key refuses, asked not to ask.
        if (try? key.signature(for: Data(Self.account.utf8))) != nil { throw Failure.notGated }
        // Nor one whose rule isn't Kore's own (an app password, presence or a password, ...).
        guard let rule = Self.rule(of: blob), let kore = Self.koreRule else { throw Failure.unreadable }
        guard rule == kore else { throw Failure.notGated }
    }

    /// What a Secure Enclave key needs to sign, as the system describes its access rule (the
    /// key read in memory, never asking; addresses left out). Nil: unreadable.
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

    /// The attribute naming a token's key by its object data (CryptoKit's `dataRepresentation`).
    private static let tokenObject = "toid"

    /// The rule of a key Kore makes now (`make`), read once: what a kept key's must be.
    package static let koreRule: String? = (try? make()).flatMap { rule(of: $0.blob) }

    private init(blob: Data, publicKey: Data) {
        (self.blob, self.publicKey) = (blob, publicKey)
    }

    /// Blocks while the system asks the owner (off the main actor).
    package func sign(_ message: Data, reason: String) throws -> Data {
        let context = LAContext()
        context.localizedReason = reason
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob, authenticationContext: context)
        return try key.signature(for: message).derRepresentation
    }

    /// The kept key, or a new one kept. A kept one that isn't gated is refused, never replaced
    /// silently: the owner removes it (Devices says so) and Allows again.
    package static func loadOrCreate(_ secrets: any NetSecrets) throws -> EnclaveApprovalKey {
        if let blob = try secrets.read(account) { return try EnclaveApprovalKey(blob: blob) }
        let made = try make()
        try secrets.write(made.blob, account)
        return made
    }
}
#endif
