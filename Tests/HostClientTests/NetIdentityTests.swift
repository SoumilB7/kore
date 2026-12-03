import CryptoKit
import Foundation
import HostClient
import KoreCore
import KoreTrust
import Synchronization
import Testing

@Suite struct NetIdentityTests {
    /// A store that's slow to answer: every first use reads before any writes.
    final class SlowSecrets: NetSecrets {
        let inner = MemorySecrets()
        func read(_ account: String) throws -> Data? {
            Thread.sleep(forTimeInterval: 0.02)
            return try inner.read(account)
        }
        func write(_ data: Data, _ account: String) throws { try inner.write(data, account) }
    }

    /// Eight first uses at once, and what each got.
    final class Race: @unchecked Sendable {
        let secrets: SlowSecrets
        let defaults: UserDefaults
        private let lock = NSLock()
        private var all: [MacIdentity] = []
        init(secrets: SlowSecrets, defaults: UserDefaults) { self.secrets = secrets; self.defaults = defaults }
        func use() {
            guard let one = try? MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults) else { return }
            lock.withLock { all.append(one) }
        }
        var made: [MacIdentity] { lock.withLock { all } }
    }

    @Test func firstUsesAtOnceMakeOneIdentity() throws {
        let secrets = SlowSecrets()
        let defaults = UserDefaults(suiteName: "net-identity-\(UUID().uuidString)")!
        let race = Race(secrets: secrets, defaults: defaults)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in race.use() }
        let made = race.made
        #expect(made.count == 8)
        let kept = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        // Every caller signs with the key that's stored, as the same device.
        #expect(made.allSatisfy { $0.signer.publicKey == kept.signer.publicKey && $0.device == kept.device })
    }

    // MARK: FileSecrets

    /// A scratch support folder of its own, gone after.
    private func scratch(_ body: (URL) throws -> Void) rethrows {
        let support = FileManager.default.temporaryDirectory.appendingPathComponent("file-secrets-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: support) }
        try body(support)
    }

    private func mode(_ url: URL) -> Int { (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? -1 }

    @Test func aFreshIdentityIsMadeOnceIntoPrivateFilesAndStaysTheSame() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: .standIn)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            let first = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            let again = try MacIdentity.loadOrCreate(secrets: FileSecrets(folder: secrets.folder, enclave: .standIn), defaults: defaults)
            #expect(first.signer.publicKey == again.signer.publicKey && first.device == again.device)
            var fresh = 0
            let key = try MacIdentity.tailnetKey(secrets: secrets) { fresh += 1 }
            #expect(try MacIdentity.tailnetKey(secrets: secrets) { fresh += 1 } == key)
            #expect(key.count == 32 && fresh == 1)
            // One 0600 file per account in a 0700 folder; nothing else left beside them.
            #expect(mode(secrets.folder) == 0o700)
            let names = try FileManager.default.contentsOfDirectory(atPath: secrets.folder.path).sorted()
            // A new Mac's key is its enclave blob: no file key at all.
            #expect(names == ["korenet-identity-enclave", "korenet-tailnet-state"])
            #expect(!first.signsWithFileKey && first.next == nil)
            for name in names { #expect(mode(secrets.folder.appendingPathComponent(name)) == 0o600) }
        }
    }

    @Test func aWriteReplacesTheFileInOneStepAndNarrowsALooseFolder() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: .standIn)
            try FileManager.default.createDirectory(at: secrets.folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try secrets.write(Data("one".utf8), "identity")
            try secrets.write(Data("two".utf8), "identity")
            #expect(try secrets.read("identity") == Data("two".utf8))
            #expect(mode(secrets.folder) == 0o700 && mode(secrets.file("identity")) == 0o600)
            #expect(try FileManager.default.contentsOfDirectory(atPath: secrets.folder.path) == ["korenet-identity"])
            #expect(try secrets.read("tailnet-state") == nil)
        }
    }

    /// Two Kore processes making the key at once (no lock between them): `link(2)` lets one file
    /// in, every other maker reads that one back; nothing is renamed over it, no temporary left.
    @Test func makersInTwoProcessesAtOnceAllGetTheFirstKey() throws {
        try scratch { support in
            let folder = FileSecrets.folder(support: support)
            let url = FileSecrets(folder: folder, enclave: .standIn).file(MacIdentity.identityAccount)
            final class Got: Sendable {
                let held = Mutex<[Data]>([])
            }
            let got = Got()
            DispatchQueue.concurrentPerform(iterations: 8) { i in
                // Each its own store, as each process has.
                let mine = Data("key-\(i)".utf8)
                if let kept = try? SecretFile.create(mine, at: url, narrow: true) { got.held.withLock { $0.append(kept) } }
            }
            let all = got.held.withLock { $0 }
            let stored = try #require(try FileSecrets(folder: folder, enclave: .standIn).read(MacIdentity.identityAccount))
            #expect(all.count == 8 && all.allSatisfy { $0 == stored })
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["korenet-identity"])
            // A key there already is the one: a later maker never replaces it.
            #expect(try FileSecrets(folder: folder, enclave: .standIn).create(Data("late".utf8), MacIdentity.identityAccount) == stored)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            try FileSecrets(folder: folder, enclave: .standIn).write(SoftwareIdentity().raw, MacIdentity.identityAccount)
            let first = try MacIdentity.loadOrCreate(secrets: FileSecrets(folder: folder, enclave: .standIn), defaults: defaults)
            #expect(try FileSecrets(folder: folder, enclave: .standIn).create(SoftwareIdentity().raw, MacIdentity.identityAccount) == first.fileKey?.raw)
        }
    }

    /// The tailnet key a process lost the race for: it takes the winner's and leaves the state
    /// alone (only the winner drops what an earlier key sealed).
    @Test func theTailnetKeyLoserKeepsTheWinnersStateAlone() throws {
        try scratch { support in
            let folder = FileSecrets.folder(support: support)
            let winner = Data(repeating: 7, count: 32)
            // The other process's key landed between this one's read and its create.
            final class Late: NetSecrets {
                let inner: FileSecrets
                let other: Data
                init(_ inner: FileSecrets, _ other: Data) { self.inner = inner; self.other = other }
                func read(_ account: String) throws -> Data? { try inner.read(account) }
                func write(_ data: Data, _ account: String) throws { try inner.write(data, account) }
                func create(_ data: Data, _ account: String) throws -> Data {
                    _ = try inner.create(other, account)
                    return try inner.create(data, account)
                }
            }
            var fresh = 0
            let key = try MacIdentity.tailnetKey(secrets: Late(FileSecrets(folder: folder, enclave: .standIn), winner)) { fresh += 1 }
            #expect(key == winner && fresh == 0)
        }
    }

    // MARK: The Secure Enclave

    /// A Mac from before (a file key): it keeps proving itself with that key, and an enclave key
    /// is made beside it, the one it hands over to. Read again, both are the same.
    @Test func anEarlierFileKeySignsUntilTheHandoverWithTheEnclaveKeyBeside() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: .standIn)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            let old = SoftwareIdentity()
            try secrets.write(old.raw, MacIdentity.identityAccount)
            let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(identity.signer.publicKey == old.publicKey && identity.signsWithFileKey)
            let next = try #require(identity.next)
            #expect(next.publicKey != old.publicKey)
            let again = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(again.signer.publicKey == old.publicKey && again.next?.publicKey == next.publicKey)
        }
    }

    /// An enclave blob this Mac can't open (brought from another Mac) never stops the file key:
    /// it signs, Devices says why (R1-N3), and the blob is set aside, so the next launch makes a
    /// fresh enclave key to hand over to.
    @Test func anEnclaveBlobFromElsewhereLeavesTheFileKeySigning() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: .standIn)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            try secrets.write(Data("not this Mac's".utf8), MacIdentity.enclaveAccount)
            let old = SoftwareIdentity()
            try secrets.write(old.raw, MacIdentity.identityAccount)
            let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(identity.signer.publicKey == old.publicKey && identity.signsWithFileKey && identity.next == nil)
            #expect(identity.note == MacIdentity.enclaveWontOpen)
            #expect(try secrets.read(MacIdentity.unopenedAccount) == Data("not this Mac's".utf8))
            let next = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(next.note == nil && next.handover?.old.publicKey == old.publicKey)
        }
    }

    /// R1-N3: no file key and a blob that won't open, or an enclave that makes no key: a file key
    /// signs (never a KoreNet with no identity), with one plain line.
    @Test func anEnclaveThatFailsFallsBackToAFileKeyWithOneLine() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: .standIn)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            try secrets.write(Data("not this Mac's".utf8), MacIdentity.enclaveAccount)
            let moved = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(moved.signsWithFileKey && moved.handover == nil && moved.note == MacIdentity.enclaveWontOpen)
            #expect(try secrets.read(MacIdentity.identityAccount) != nil)
        }
        try scratch { support in
            struct Refused: Error {}
            let broken = EnclaveKeys(make: { throw Refused() }, open: { _ in throw Refused() })
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: broken)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            let made = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(made.signsWithFileKey && made.note == MacIdentity.enclaveMadeNoKey)
            #expect(try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults).signer.publicKey == made.signer.publicKey)
        }
    }

    /// This Mac's own Secure Enclave, a blob that isn't its own: the file-key fallback, checked on
    /// the real hardware (skipped on a Mac without an enclave).
    @Test(.enabled(if: EnclaveKeys.hardware != nil)) func thisMacsEnclaveRefusingABlobFallsBackToAFileKey() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: EnclaveKeys.hardware)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            try secrets.write(Data(repeating: 7, count: 284), MacIdentity.enclaveAccount)
            let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(identity.signsWithFileKey && identity.note == MacIdentity.enclaveWontOpen)
            let sig = try identity.signer.sign(Data("probe".utf8))
            #expect(IdentityProof.verify(sig, over: Data("probe".utf8), key: identity.signer.publicKey))
            // Next launch: a fresh enclave key, handed over to.
            let next = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(next.note == nil && next.handover != nil)
        }
    }

    /// No enclave (a Mac without one): a file key, as before, and nothing to hand over to.
    @Test func withoutAnEnclaveTheKeyIsAFile() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: nil)
            let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!)
            #expect(identity.signsWithFileKey && identity.next == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: secrets.folder.path) == ["korenet-identity"])
        }
    }

    /// This Mac's own Secure Enclave: the blob kept is 0600, opens again in a new store, and signs
    /// what the box's and phone's verifier accepts (DER ECDSA over SHA-256). The blob holds no key
    /// material another Mac could use. Skipped on a Mac without an enclave.
    @Test(.enabled(if: EnclaveKeys.hardware != nil)) func theHardwareEnclaveKeySignsAndReopens() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support))
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            #expect(!identity.signsWithFileKey)
            let blob = try #require(try secrets.read(MacIdentity.enclaveAccount))
            #expect(mode(secrets.file(MacIdentity.enclaveAccount)) == 0o600)
            // Not a 32-byte scalar: the enclave's sealed blob.
            #expect(blob.count != 32)
            let again = try MacIdentity.loadOrCreate(secrets: FileSecrets(folder: secrets.folder), defaults: defaults)
            #expect(again.signer.publicKey == identity.signer.publicKey)
            let message = Data("binding".utf8)
            let signature = try P256.Signing.ECDSASignature(derRepresentation: again.signer.sign(message))
            let key = try P256.Signing.PublicKey(derRepresentation: identity.signer.publicKey)
            #expect(key.isValidSignature(signature, for: message))
        }
    }

    /// The identity and the tailnet's state stay out of Time Machine.
    @Test func secretsAndTailnetStateAreKeptOutOfBackups() throws {
        try scratch { support in
            let folders = NetEnvironment.backupExcluded(support: support)
            #expect(folders.map(\.lastPathComponent) == ["secrets", "tailnet"])
            for folder in folders {
                #expect(!BackupExclusion.isExcluded(folder))
                BackupExclusion.exclude(folder)
                #expect(BackupExclusion.isExcluded(folder))
            }
        }
    }

    @Test func aLooseFileSaysTheExactFix() {
        let path = "/Users/me/Library/Application Support/Kore/secrets/korenet-identity"
        #expect(NetSecretsError.loose(path).description
            == "korenet-identity is readable by others · chmod 600 '\(path)', or delete it to make a new key")
    }

    @Test func aFileOthersCanReadIsRefusedNeverReplaced() throws {
        try scratch { support in
            let secrets = FileSecrets(folder: FileSecrets.folder(support: support), enclave: .standIn)
            let defaults = UserDefaults(suiteName: "file-secrets-\(UUID().uuidString)")!
            let made = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
            // The key a new Mac keeps: its enclave blob.
            let file = secrets.file(MacIdentity.enclaveAccount)
            for loose in [0o640, 0o604, 0o660] {
                try FileManager.default.setAttributes([.posixPermissions: loose], ofItemAtPath: file.path)
                #expect(throws: NetSecretsError.loose(file.path)) { _ = try secrets.read(MacIdentity.enclaveAccount) }
                // Never a new key over it: the identity stays unread until the file is the owner's again.
                #expect(throws: NetSecretsError.self) { _ = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults) }
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            #expect(try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults).signer.publicKey == made.signer.publicKey)
        }
    }
}
