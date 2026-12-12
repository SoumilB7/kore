#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation
import KoreCore
import KoreTrust
import Synchronization

package protocol NetSecrets: Sendable {
    func read(_ account: String) throws -> Data?
    func write(_ data: Data, _ account: String) throws
    func create(_ data: Data, _ account: String) throws -> Data
    var enclave: EnclaveKeys? { get }
    func remove(_ account: String) throws
}

extension NetSecrets {
    package var enclave: EnclaveKeys? { nil }

    package func remove(_ account: String) throws {}

    package func create(_ data: Data, _ account: String) throws -> Data {
        if let kept = try read(account) { return kept }
        try write(data, account)
        return data
    }
}

// Refuse a secrets file others can read: its key may be known. Files 0600 in a 0700 folder.
package struct FileSecrets: NetSecrets {
    package static var standard: URL { folder(support: KoreFolders.support) }

    package static func folder(support: URL) -> URL { support.appendingPathComponent("secrets", isDirectory: true) }

    package let folder: URL
    package let enclave: EnclaveKeys?

    package init(folder: URL = FileSecrets.standard, enclave: EnclaveKeys? = EnclaveKeys.hardware) {
        self.folder = folder
        self.enclave = enclave
    }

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

    package func create(_ data: Data, _ account: String) throws -> Data {
        let url = file(account)
        do { return try SecretFile.create(data, at: url, narrow: true) } catch is SecretFile.Loose { throw NetSecretsError.loose(url.path) }
    }

    func excludeFromBackup() { BackupExclusion.exclude(folder) }
}

package enum BackupExclusion {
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

package struct EnclaveKeys: Sendable {
    package var make: @Sendable () throws -> (signer: any IdentitySigner, blob: Data)
    package var open: @Sendable (Data) throws -> any IdentitySigner

    package init(
        make: @escaping @Sendable () throws -> (signer: any IdentitySigner, blob: Data), open: @escaping @Sendable (Data) throws -> any IdentitySigner
    ) {
        self.make = make
        self.open = open
    }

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

    package static let standIn = EnclaveKeys(
        make: {
            let made = SoftwareIdentity()
            return (StandInEnclave(key: made), made.raw)
        }, open: { StandInEnclave(key: try SoftwareIdentity(raw: $0)) })
}

#if canImport(CryptoKit) && os(macOS)
struct EnclaveIdentity: IdentitySigner {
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

    package func sign(_ message: Data) throws -> Data {
        try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: blob).signature(for: message).derRepresentation
    }
}
#endif

package enum NetSecretsError: Error, Equatable, CustomStringConvertible {
    case loose(String)
    case unreadable(String)

    package var description: String {
        switch self {
        case .loose(let path):
            let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
            return "\((path as NSString).lastPathComponent) is readable by others · chmod 600 \(quoted), or delete it to make a new key"
        case .unreadable(let name): return "\(name) couldn't be read"
        }
    }
}

package final class MemorySecrets: NetSecrets {
    private let kept = Mutex<[String: Data]>([:])
    private let counted = Mutex(0)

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

package struct MacIdentity: Sendable {
    package static let deviceKey = "koreNetDevice"
    package static let identityAccount = "identity"
    package static let enclaveAccount = "identity-enclave"
    package static let tailnetAccount = "tailnet-state"

    package let device: UUID
    package let signer: any IdentitySigner
    package let next: (any IdentitySigner)?
    package let signsWithFileKey: Bool
    package let note: String?

    package init(device: UUID, signer: any IdentitySigner, next: (any IdentitySigner)? = nil, signsWithFileKey: Bool = true, note: String? = nil) {
        self.device = device
        self.signer = signer
        self.next = next
        self.signsWithFileKey = signsWithFileKey
        self.note = note
    }

    package static let enclaveMadeNoKey = "This Mac's key is a file: the Secure Enclave didn't make one."
    package static let enclaveWontOpen = "This Mac's Secure Enclave key won't open here, so its key is a file now: set up boxes and phones again."

    package static let unopenedAccount = "identity-enclave-unopened"

    private static func enclaveLine(_ secrets: any NetSecrets) -> String {
        guard let blob = try? secrets.read(enclaveAccount) else { return enclaveMadeNoKey }
        if (try? secrets.write(blob, unopenedAccount)) != nil { try? secrets.remove(enclaveAccount) }
        return enclaveWontOpen
    }

    private static let making = NSLock()

    package static func loadOrCreate(secrets: any NetSecrets, defaults: UserDefaults) throws -> MacIdentity {
        making.lock()
        defer { making.unlock() }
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
            var enclave: (any IdentitySigner)?
            do {
                enclave = try enclaveKey(secrets)
            } catch let file as NetSecretsError {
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

    private static func enclaveKey(_ secrets: any NetSecrets) throws -> (any IdentitySigner)? {
        guard let keys = secrets.enclave else { return nil }
        if let blob = try secrets.read(enclaveAccount) {
            return try keys.open(blob)
        }
        let made = try keys.make()
        let kept = try secrets.create(made.blob, enclaveAccount)
        return kept == made.blob ? made.signer : try keys.open(kept)
    }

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
        if key == made { fresh() }
        return key
    }

    package static func isEnclave(_ signer: any IdentitySigner) -> Bool { !(signer is MacKeyHandover) && !(signer is SoftwareIdentity) }

    package var handover: MacKeyHandover? { signer as? MacKeyHandover }

    package var fileKey: SoftwareIdentity? { signsWithFileKey ? (handover?.old ?? signer) as? SoftwareIdentity : nil }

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

    package func enroll(name: String) -> (name: String, key: Data) { (name, signer.publicKey) }
}

struct StandInEnclave: IdentitySigner {
    package let key: SoftwareIdentity
    package var publicKey: Data { key.publicKey }
    package func sign(_ message: Data) throws -> Data { try key.sign(message) }
}

package final class MacKeyHandover: PeerSigner {
    package static let account = "identity-handover"

    package let device: UUID
    package let old: any IdentitySigner
    package let new: any IdentitySigner
    private let secrets: any NetSecrets
    private let took: Mutex<Set<UUID>>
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

    func tryNew(_ peer: UUID) { _ = tried.withLock { $0.insert(peer) } }
    package func trying(_ peer: UUID) -> Bool { tried.withLock { $0.contains(peer) } }

    package var moved: Set<UUID> { took.withLock { $0 } }

    package func waits(_ peer: UUID) -> Bool { !moved.contains(peer) }

    package func ask(at now: Date) throws -> RekeyWire.Ask {
        try RekeyWire.Ask(id: "rekey-" + UUID().uuidString.prefix(8).lowercased(), device: device, old: old, new: new, at: now)
    }

    package func taken(by peer: UUID) {
        let all = took.withLock { took in
            took.insert(peer)
            return took
        }
        try? secrets.write(Data((try? JSONEncoder().encode(all.sorted { $0.uuidString < $1.uuidString })) ?? Data()), Self.account)
    }
}
