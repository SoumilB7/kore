#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import KoreCore
import KoreTrust
import Synchronization

/// Small secrets KoreNet keeps on this Mac: the identity key's scalar and `kore-tailnet`'s state
/// key. Files in Kore's support folder in Kore (`FileSecrets`); memory in tests. Kore makes no
/// Keychain call: the owner chose files, so the app runs free of it (2026-11-21).
package protocol NetSecrets: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, _ account: String) throws
    /// Keeps `data` only when the account has nothing yet; returns what it holds after (another
    /// process's, made first, wins: a key is never replaced by a second one).
    func create(_ data: Data, _ account: String) throws -> Data
    /// Where this store's identity keys are made: the Secure Enclave for the real files (nil when
    /// this Mac has none), a stand-in in tests.
    var enclave: EnclaveKeys? { get }
    /// The account's secret gone (a key every peer has moved off); nothing there is fine.
    func remove(_ account: String) throws
}

extension NetSecrets {
    /// No enclave: identity keys are files, as before.
    package var enclave: EnclaveKeys? { nil }

    /// A store that can't remove keeps what it has: the old key stays, never half gone.
    package func remove(_ account: String) throws {}

    package func create(_ data: Data, _ account: String) throws -> Data {
        if let kept = try read(account) { return kept }
        try write(data, account)
        return data
    }
}

/// One file per account in a folder only its owner can enter (0700), each file 0600, written
/// through a temporary file renamed into place. Each defaults domain keeps its own: the folder is
/// under `KoreFolders.support`, which is the owner's `Kore/` only for the owner's Kore, so a dev
/// binary, a storyline host or a test never reads or writes the owner's identity. A file anyone
/// else could read is refused, never used: its key may be known.
package struct FileSecrets: NetSecrets {
    /// This process's folder: `<support>/secrets`.
    package static var standard: URL { folder(support: KoreFolders.support) }

    package static func folder(support: URL) -> URL { support.appendingPathComponent("secrets", isDirectory: true) }

    package let folder: URL
    /// The Secure Enclave on a Mac that has one (`EnclaveKeys.hardware`).
    package let enclave: EnclaveKeys?

    package init(folder: URL = FileSecrets.standard, enclave: EnclaveKeys? = EnclaveKeys.hardware) {
        self.folder = folder
        self.enclave = enclave
    }

    /// The file an account's secret is kept in (`korenet-identity`, `korenet-tailnet-state`).
    package func file(_ account: String) -> URL { folder.appendingPathComponent(Self.fileName(account)) }

    package static func fileName(_ account: String) -> String {
        "korenet-" + String(account.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
    }

    package func read(_ account: String) throws -> Data? {
        let url = file(account)
        do { return try SecretFile.read(url) } catch is SecretFile.Loose { throw NetSecretsError.loose(url.path) } catch {
            throw NetSecretsError.unreadable(url.lastPathComponent)
        }
    }

    package func write(_ data: Data, _ account: String) throws {
        try SecretFile.write(data, to: file(account), narrow: true)
    }

    package func remove(_ account: String) throws {
        do { try FileManager.default.removeItem(at: file(account)) } catch CocoaError.fileNoSuchFile {}
    }

    /// Two Kore processes making a key at once: `link(2)` lets one file in, the other reads it.
    package func create(_ data: Data, _ account: String) throws -> Data {
        let url = file(account)
        do { return try SecretFile.create(data, at: url, narrow: true) } catch is SecretFile.Loose { throw NetSecretsError.loose(url.path) }
    }

    /// Out of Time Machine: the folder and what's in it (the flag is the folder's own, kept).
    package func excludeFromBackup() { BackupExclusion.exclude(folder) }
}

/// Keeps Kore's secrets and the tailnet's state out of backups: a backup is a copy off this Mac.
package enum BackupExclusion {
    /// Marks `url` excluded (made first when it's a missing folder); quietly does nothing when it
    /// can't (a backup then holds it, as before).
    package static func exclude(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var url = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    package static func isExcluded(_ url: URL) -> Bool {
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?.isExcludedFromBackup == true
    }
}

/// Where identity keys that never leave this Mac are made and opened again: each is kept only as
/// a blob its maker alone can use (the Secure Enclave's, sealed to this Mac's chip).
package struct EnclaveKeys: Sendable {
    package var make: @Sendable () throws -> (signer: any IdentitySigner, blob: Data)
    package var open: @Sendable (Data) throws -> any IdentitySigner

    package init(
        make: @escaping @Sendable () throws -> (signer: any IdentitySigner, blob: Data), open: @escaping @Sendable (Data) throws -> any IdentitySigner
    ) {
        self.make = make
        self.open = open
    }

    /// This Mac's Secure Enclave (CryptoKit: no Keychain item, no entitlement); nil without one.
    package static var hardware: EnclaveKeys? {
        #if canImport(CryptoKit) && os(macOS)
        guard SecureEnclave.isAvailable else { return nil }
        return EnclaveKeys(
            make: {
                let made = try EnclaveIdentity()
                return (made, made.blob)
            }, open: { try EnclaveIdentity(blob: $0) })
        #else
        return nil
        #endif
    }

    /// A software key in the enclave's place (tests): the blob is its scalar, the key reads as an
    /// enclave key (`StandInEnclave`) as the real one does.
    package static let standIn = EnclaveKeys(
        make: {
            let made = SoftwareIdentity()
            return (StandInEnclave(key: made), made.raw)
        }, open: { StandInEnclave(key: try SoftwareIdentity(raw: $0)) })
}

#if canImport(CryptoKit) && os(macOS)
/// A P-256 identity key in this Mac's Secure Enclave: what's kept is CryptoKit's encrypted blob,
/// which only this chip can use. Copied off the Mac it signs nothing; on this Mac, a process of
/// the same user can still ask the enclave to sign with it.
package struct EnclaveIdentity: IdentitySigner {
    package let blob: Data
    package let publicKey: Data

    package init() throws {
        let key = try SecureEnclave.P256.Signing.PrivateKey()
        blob = key.dataRepresentation
        publicKey = key.publicKey.derRepresentation
    }

    package init(blob: Data) throws {
        let key = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob)
        self.blob = blob
        publicKey = key.publicKey.derRepresentation
    }

    /// DER, as every other identity's (`IdentitySigner`).
    package func sign(_ message: Data) throws -> Data {
        try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob).signature(for: message).derRepresentation
    }
}
#endif

package enum NetSecretsError: Error, Equatable, CustomStringConvertible {
    /// Group or others may read or write it (or it isn't a plain file of this user's): its path.
    case loose(String)
    case unreadable(String)

    /// The line Kore shows, with the one fix: the file narrowed, or gone (a new key is made).
    package var description: String {
        switch self {
        case .loose(let path):
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "\((path as NSString).lastPathComponent) is readable by others · chmod 600 \(quoted), or delete it to make a new key"
        case .unreadable(let name): return "\(name) couldn't be read"
        }
    }
}

/// Secrets in memory (tests); `reads` counts every read.
package final class MemorySecrets: NetSecrets {
    private let kept = Mutex<[String: Data]>([:])
    private let counted = Mutex(0)

    /// Software keys in the enclave's place (`standIn`), or nil: a Mac without one.
    package let enclave: EnclaveKeys?

    package init(enclave: EnclaveKeys? = .standIn) { self.enclave = enclave }

    package var reads: Int { counted.withLock { $0 } }

    package func read(_ account: String) throws -> Data? {
        counted.withLock { $0 += 1 }
        return kept.withLock { $0[account] }
    }

    package func write(_ data: Data, _ account: String) throws { kept.withLock { $0[account] = data } }

    package func remove(_ account: String) throws { _ = kept.withLock { $0.removeValue(forKey: account) } }

    package func create(_ data: Data, _ account: String) throws -> Data {
        kept.withLock { kept in
            if let there = kept[account] { return there }
            kept[account] = data
            return data
        }
    }
}

/// This Mac on KoreNet: its device id (kept in Kore's settings) and its P-256 identity key, both
/// made on first use. The key is made in the Secure Enclave (`EnclaveKeys`): what's kept is its
/// blob, in a 0600 file, useless off this Mac. A Mac with an earlier key (its scalar in a 0600
/// file, `FileSecrets`) keeps signing with that one, the enclave key made beside it as `next`,
/// until each of its boxes and phones has taken the handover to it; a Mac without an enclave
/// keeps a file key. (A key once in the Keychain was replaced in 0.3.7: never read.)
package struct MacIdentity: Sendable {
    package static let deviceKey = "koreNetDevice"
    package static let identityAccount = "identity"
    package static let enclaveAccount = "identity-enclave"
    package static let tailnetAccount = "tailnet-state"

    package let device: UUID
    /// The key this Mac proves itself with now.
    package let signer: any IdentitySigner
    /// The enclave key an earlier file key hands over to; nil once `signer` is it (or there's no
    /// enclave).
    package let next: (any IdentitySigner)?
    /// Whether `signer` is a file key, one anyone of this Mac's user could copy off it.
    package let signsWithFileKey: Bool
    /// The Secure Enclave failed this Mac (R1-N3): why its key is a file, in one plain line.
    package let note: String?

    package init(device: UUID, signer: any IdentitySigner, next: (any IdentitySigner)? = nil, signsWithFileKey: Bool = true, note: String? = nil) {
        self.device = device
        self.signer = signer
        self.next = next
        self.signsWithFileKey = signsWithFileKey
        self.note = note
    }

    /// The enclave made no key: a file key signs (Devices says so).
    package static let enclaveMadeNoKey = "This Mac's key is a file: the Secure Enclave didn't make one."
    /// Its blob won't open here (another Mac's, a logic board changed): a file key signs.
    package static let enclaveWontOpen = "This Mac's Secure Enclave key won't open here, so its key is a file now: set up boxes and phones again."

    /// Where a blob that won't open is set aside: kept, never used, so the next launch makes a
    /// fresh enclave key (and hands over to it) instead of failing on it again.
    package static let unopenedAccount = "identity-enclave-unopened"

    /// The line for an enclave that failed; a blob that won't open is set aside.
    private static func enclaveLine(_ secrets: any NetSecrets) -> String {
        guard let blob = try? secrets.read(enclaveAccount) else { return enclaveMadeNoKey }
        if (try? secrets.write(blob, unopenedAccount)) != nil { try? secrets.remove(enclaveAccount) }
        return enclaveWontOpen
    }

    /// One maker at a time: two first uses at once (the listener's read off the main actor, a box's
    /// enroll, a phone's card) each found no key and wrote their own, and the one that lost kept
    /// signing with a key no longer stored, so every phone's welcome failed its proof.
    private static let making = NSLock()

    /// Off the main actor: it reads a file.
    package static func loadOrCreate(secrets: any NetSecrets, defaults: UserDefaults) throws -> MacIdentity {
        making.lock()
        defer { making.unlock() }
        // The lock is this process's; another Kore making one at once is `create`'s: the file
        // made first is the key, the other process reads it.
        let device: UUID
        if let kept = defaults.string(forKey: deviceKey).flatMap(UUID.init(uuidString:)) {
            device = kept
        } else {
            device = UUID()
            defaults.set(device.uuidString.lowercased(), forKey: deviceKey)
        }
        let signer: any IdentitySigner
        var next: (any IdentitySigner)?
        var file = true
        var note: String?
        if let raw = try secrets.read(identityAccount) {
            // An earlier file key signs until the handover: to each peer the key it holds
            // (`MacKeyHandover`), the enclave's waiting as `next`. An enclave that fails (a blob
            // brought from another Mac) never stops the file key; Devices says why it's a file.
            let old = try SoftwareIdentity(raw: raw)
            do {
                next = try enclaveKey(secrets)
            } catch let file as NetSecretsError {
                throw file
            } catch {
                note = enclaveLine(secrets)
            }
            signer = next.map { MacKeyHandover(device: device, old: old, new: $0, secrets: secrets) } ?? old
        } else {
            // The enclave's key; if it can't make one or open its blob (R1-N3), a file key, said
            // in one plain line, never a KoreNet with no identity. The blob stays where it is.
            var enclave: (any IdentitySigner)?
            do {
                enclave = try enclaveKey(secrets)
            } catch let file as NetSecretsError {
                // The blob's file itself (readable by others, unreadable): its own fix, never a new key.
                throw file
            } catch {
                note = enclaveLine(secrets)
            }
            if let enclave {
                signer = enclave
                file = false
            } else {
                signer = try SoftwareIdentity(raw: secrets.create(SoftwareIdentity().raw, identityAccount))
            }
        }
        return MacIdentity(device: device, signer: signer, next: next, signsWithFileKey: file, note: note)
    }

    /// The enclave key: its blob read back, else made (another process's, kept first, wins);
    /// nil without an enclave. A blob this Mac's enclave can't open (one copied here from another
    /// Mac) is refused, never used.
    private static func enclaveKey(_ secrets: any NetSecrets) throws -> (any IdentitySigner)? {
        guard let keys = secrets.enclave else { return nil }
        if let blob = try secrets.read(enclaveAccount) {
            return try keys.open(blob)
        }
        let made = try keys.make()
        let kept = try secrets.create(made.blob, enclaveAccount)
        return kept == made.blob ? made.signer : try keys.open(kept)
    }

    /// `kore-tailnet`'s 32-byte state key, made on first use. `fresh` runs when it's made: the
    /// state sealed under an earlier key (one kept in the Keychain) can't be opened by it, so it
    /// goes and the node signs in afresh.
    package static func tailnetKey(secrets: any NetSecrets, fresh: () -> Void = {}) throws -> Data {
        making.lock()
        defer { making.unlock() }
        if let key = try secrets.read(tailnetAccount) {
            guard key.count == 32 else { throw NetSecretsError.unreadable(FileSecrets.fileName(tailnetAccount)) }
            return key
        }
        let made = secureRandom(32)
        let key = try secrets.create(made, tailnetAccount)
        guard key.count == 32 else { throw NetSecretsError.unreadable(FileSecrets.fileName(tailnetAccount)) }
        // Only the process whose key went in drops the state an earlier key sealed.
        if key == made { fresh() }
        return key
    }

    /// Whether `signer` is the Secure Enclave key alone: not a file key, and not mid handover
    /// (where the key given out is still the file key). Enrolls and the phones' directory say so.
    package static func isEnclave(_ signer: any IdentitySigner) -> Bool { !(signer is MacKeyHandover) && !(signer is SoftwareIdentity) }

    /// The handover under way: the old file key, the enclave's, and who took it.
    package var handover: MacKeyHandover? { signer as? MacKeyHandover }

    /// The file key it signs with (to some peers, mid-handover); nil once it's the enclave's.
    package var fileKey: SoftwareIdentity? { signsWithFileKey ? (handover?.old ?? signer) as? SoftwareIdentity : nil }

    /// Every device in this Mac's book (`peers`, itself aside) took the enclave key, as the
    /// handover's own record says: the old key's file goes, with that record, and the enclave key
    /// signs for all. An empty book (or one that couldn't be read, which never gets here) never
    /// lets it go: a device this Mac can't list may still hold the old key. Done when an identity
    /// is first read (at launch), so one run never gives two keys out as its own.
    package func finished(peers: [UUID], secrets: any NetSecrets) -> MacIdentity {
        let others = Set(peers).subtracting([device])
        guard let handover, !others.isEmpty, others.isSubset(of: handover.moved) else { return self }
        do {
            try secrets.remove(Self.identityAccount)
        } catch {
            return self
        }
        try? secrets.remove(MacKeyHandover.account)
        return MacIdentity(device: device, signer: handover.new, next: nil, signsWithFileKey: false, note: note)
    }

    /// What this Mac tells a box it enrolls at.
    package func enroll(name: String) -> (name: String, key: Data) { (name, signer.publicKey) }
}

/// The stand-in enclave's key (tests): a software key that isn't a file key.
package struct StandInEnclave: IdentitySigner {
    package let key: SoftwareIdentity
    package var publicKey: Data { key.publicKey }
    package func sign(_ message: Data) throws -> Data { try key.sign(message) }
}

/// A Mac moving from its earlier file key to its enclave key (RC1, `device.rekey`): to each peer
/// it proves itself with the key that peer holds, the old one until the peer took the handover
/// (both keys signing it). A device that doesn't know this Mac yet is given the old key too, and
/// handed over like the rest: one rule, never a peer told a key it can't check. Who took it is
/// kept in the secrets folder; once every device in the book has, the old key goes
/// (`MacIdentity.finished`).
package final class MacKeyHandover: PeerSigner {
    package static let account = "identity-handover"

    package let device: UUID
    package let old: any IdentitySigner
    package let new: any IdentitySigner
    private let secrets: any NetSecrets
    private let took: Mutex<Set<UUID>>
    /// Peers that turned the old key away, tried with the new one this run (not kept until one
    /// takes it): a box that holds the enclave key already (set up again, its console).
    private let tried = Mutex<Set<UUID>>([])

    package init(device: UUID, old: any IdentitySigner, new: any IdentitySigner, secrets: any NetSecrets) {
        self.device = device
        self.old = old
        self.new = new
        self.secrets = secrets
        let kept = (try? secrets.read(Self.account)).flatMap { try? JSONDecoder().decode([UUID].self, from: $0) } ?? []
        took = Mutex(Set(kept))
    }

    package var publicKey: Data { old.publicKey }
    package func sign(_ message: Data) throws -> Data { try old.sign(message) }
    package func signer(for peer: UUID) -> any IdentitySigner { moved.contains(peer) || trying(peer) ? new : old }

    /// `peer` turned the old key away: its next proof is with the new key.
    package func tryNew(_ peer: UUID) { _ = tried.withLock { $0.insert(peer) } }
    package func trying(_ peer: UUID) -> Bool { tried.withLock { $0.contains(peer) } }

    /// The peers that took the new key.
    package var moved: Set<UUID> { took.withLock { $0 } }

    /// Whether `peer` still holds the old key.
    package func waits(_ peer: UUID) -> Bool { !moved.contains(peer) }

    /// The handover, signed by both keys, as of `now`.
    package func ask(at now: Date) throws -> RekeyWire.Ask {
        try RekeyWire.Ask(id: "rekey-" + UUID().uuidString.prefix(8).lowercased(), device: device, old: old, new: new, at: now)
    }

    /// `peer` took the new key (its `device.rekey.result` said ok): kept, so a restart signs to it
    /// with the new one.
    package func taken(by peer: UUID) {
        let all = took.withLock { took in
            took.insert(peer)
            return took
        }
        try? secrets.write(Data((try? JSONEncoder().encode(all.sorted { $0.uuidString < $1.uuidString })) ?? Data()), Self.account)
    }
}
