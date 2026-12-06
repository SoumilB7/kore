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
/// (`SecAccessControl` `.userPresence`: Touch ID, or the Mac's password), so every signature needs
/// the owner at the Mac, whoever asks for it. What's kept is CryptoKit's encrypted blob in Kore's
/// secrets folder (0600): no Keychain item. It signs service approvals and nothing else.
package struct EnclaveApprovalKey: ServiceApprover {
    package static let account = "service-approval"

    package let blob: Data
    package let publicKey: Data

    package enum Failure: Error, CustomStringConvertible {
        case noEnclave(String)
        /// The kept key signs without the owner: not one Kore made.
        case notGated
        package var description: String {
            switch self {
            case .noEnclave(let why): "This Mac can't make a key that needs you to sign (\(why))."
            case .notGated: "Kore's service-approval key signs without you: it isn't one Kore made."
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
    }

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
