import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

package struct DeviceBook: Sendable {
    package let url: URL
    package let folder: Bool

    package init(url: URL) {
        self.url = url
        folder = false
    }

    package init(folder: URL) {
        url = folder
        self.folder = true
    }

    private var revFile: URL { url.appendingPathComponent("rev.json") }

    private var vouchFile: URL { folder ? url.appendingPathComponent("vouches.json") : url.deletingPathExtension().appendingPathExtension("vouches.json") }

    package static let vouchFor: TimeInterval = 72 * 3600

    package static let staleCap = "stale"

    package struct Vouch: Codable, Equatable, Sendable {
        package var rev: Int
        package var at: Date

        package init(rev: Int, at: Date) {
            self.rev = rev
            self.at = at
        }
    }

    private struct VouchFile: Codable {
        var v = 1
        var macs: [String: Vouch]
    }

    package func vouches() -> [UUID: Vouch] { (try? readVouches()) ?? [:] }

    func readVouches() throws -> [UUID: Vouch] {
        guard let data = try PrivateFile.read(vouchFile) else { return [:] }
        guard let kept = try? TrustJSON.decoder().decode(VouchFile.self, from: data), kept.v == 1 else { throw TrustError.io("vouches unreadable") }
        return Dictionary(kept.macs.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } }, uniquingKeysWith: { a, _ in a })
    }

    private func vouch(_ mac: UUID, rev: Int, at now: Date) throws {
        var all = vouches()
        all[mac] = Vouch(rev: max(rev, all[mac]?.rev ?? 0), at: now)
        let macs = Dictionary(all.map { ($0.key.uuidString.lowercased(), $0.value) }, uniquingKeysWith: { a, _ in a })
        try PrivateFile.write(try TrustJSON.encoder().encode(VouchFile(macs: macs)), to: vouchFile)
    }

    package func vouched() throws -> Date? {
        let book = try read()
        let owners = Set(book.devices.filter { $0.kind == .mac && $0.owner }.map(\.id))
        return try readVouches().filter { owners.contains($0.key) }.map(\.value.at).max()
    }

    private var revokedFile: URL { folder ? url.appendingPathComponent("revoked.json") : url.deletingPathExtension().appendingPathExtension("revoked.json") }

    package struct Revocations: Codable, Equatable, Sendable {
        package var v = 2
        package var epoch: Int
        package var devices: [Revoked]

        package init(epoch: Int, devices: [Revoked]) {
            self.epoch = epoch
            self.devices = devices
        }

        package static let none = Revocations(epoch: 0, devices: [])

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            v = try c.decode(Int.self, forKey: .v)
            guard v == 1 || v == 2 else { throw TrustError.io("revoked version \(v)") }
            var devices = try c.decode([Revoked].self, forKey: .devices)
            if v == 1 {
                for i in devices.indices { devices[i].epoch = i + 1 }
                epoch = devices.count
                v = 2
            } else {
                epoch = try c.decode(Int.self, forKey: .epoch)
            }
            let most = epoch
            guard most >= 0, devices.allSatisfy({ $0.epoch <= most }) else { throw TrustError.io("revoked epoch") }
            self.devices = devices
        }
    }

    package func revoked() throws -> [Revoked] { try revocations().devices }

    package func revocations() throws -> Revocations {
        guard let data = try PrivateFile.read(revokedFile) else { return .none }
        guard let kept = try? TrustJSON.decoder().decode(Revocations.self, from: data) else { throw TrustError.io("revoked unreadable") }
        return kept
    }

    private func keepRevoked(_ next: Revocations, over before: Revocations) throws {
        guard next != before else { return }
        var next = next
        next.devices = Array(next.devices.suffix(Revoked.most))
        try PrivateFile.write(try TrustJSON.encoder().encode(next), to: revokedFile)
    }

    private func sift(_ records: [DeviceRecord]) throws -> [DeviceRecord] {
        let held = try revoked()
        return records.filter { r in !held.contains { $0.blocks(r) } }
    }

    static func proposal(_ pushed: DeviceRecord, over held: DeviceRecord?) -> DeviceRecord {
        var record = pushed
        guard let held else {
            record.approvalKey = nil
            return record
        }
        record.identityKey = held.identityKey
        record.enclaveKey = held.enclaveKey
        record.approvalKey = held.approvalKey
        record.lastSeen = held.lastSeen
        if !held.sshOnly {
            record.userId = held.userId
            record.tags = held.tags
            let learned = held.nodeKeys + pushed.nodeKeys.filter { !held.nodeKeys.contains($0) && $0 != Binding.Route.sshNodeKey }
            record.nodeKeys = Array(learned.suffix(DeviceRecord.maxNodeKeys))
        }
        return record
    }

    private func recordFile(_ id: UUID) -> URL { url.appendingPathComponent(id.uuidString.lowercased() + ".json") }

    package struct Contents: Codable, Equatable, Sendable {
        package var v = 1
        package var rev: Int
        package var devices: [DeviceRecord]
        package var removed: [Removal] = []

        package init(rev: Int, devices: [DeviceRecord], removed: [Removal] = []) {
            self.rev = rev
            self.devices = devices
            self.removed = removed
        }

        package static let empty = Contents(rev: 0, devices: [])

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            v = try c.decode(Int.self, forKey: .v)
            guard v == 1 else { throw TrustError.io("version \(v)") }
            rev = try c.decode(Int.self, forKey: .rev)
            devices = try c.decode([DeviceRecord].self, forKey: .devices)
            removed = try c.decodeIfPresent([Removal].self, forKey: .removed) ?? []
            guard rev >= 0, Set(devices.map(\.id)).count == devices.count else { throw TrustError.io("rev or ids") }
        }
    }

    package func read() throws -> Contents {
        guard folder else { return try readFile() }
        return try locked(LOCK_SH) { try readFolder() }
    }

    private func readFile() throws -> Contents {
        guard let data = try PrivateFile.read(url) else { return .empty }
        do {
            return try TrustJSON.decoder().decode(Contents.self, from: data)
        } catch {
            throw TrustError.io("unreadable (\(error))")
        }
    }

    private struct RevFile: Codable {
        var v = 1
        var rev: Int
    }

    private func readFolder() throws -> Contents {
        var rev = 0
        if let data = try PrivateFile.read(revFile) {
            guard let kept = try? TrustJSON.decoder().decode(RevFile.self, from: data), kept.v == 1, kept.rev >= 0 else {
                throw TrustError.io("unreadable rev")
            }
            rev = kept.rev
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
        var devices: [DeviceRecord] = []
        for name in names.sorted() where name.hasSuffix(".json") {
            guard let id = UUID(uuidString: String(name.dropLast(5))) else { continue }
            if let record = try readRecord(id) { devices.append(record) }
        }
        devices.sort { $0.added == $1.added ? $0.id.uuidString < $1.id.uuidString : $0.added < $1.added }
        return Contents(rev: rev, devices: devices)
    }

    private func readRecord(_ id: UUID) throws -> DeviceRecord? {
        guard let data = try PrivateFile.read(recordFile(id)) else { return nil }
        guard let record = try? TrustJSON.decoder().decode(DeviceRecord.self, from: data), record.id == id else {
            throw TrustError.io("unreadable \(id.uuidString.lowercased()).json")
        }
        return record
    }

    package func record(_ id: UUID) throws -> DeviceRecord? {
        if folder { return try readRecord(id) }
        return try read().devices.first { $0.id == id }
    }

    package func record(nodeKey: String) throws -> DeviceRecord? { try read().devices.first { $0.nodeKeys.contains(nodeKey) } }

    @discardableResult
    package func update(_ change: (inout [DeviceRecord]) throws -> Void) throws -> Contents {
        try locked {
            var book = try readUnlocked()
            var devices = book.devices
            try change(&devices)
            guard devices != book.devices else { return book }
            for record in devices { try record.validate() }
            guard Set(devices.map(\.id)).count == devices.count else { throw TrustError.invalidRecord("duplicate id") }
            let before = book
            book.devices = devices
            book.rev += 1
            try write(book, over: before)
            if folder, let held = try? revocations(), !held.devices.isEmpty {
                let ids = Set(devices.map(\.id))
                var next = held
                next.devices.removeAll { ids.contains($0.id) }
                if next.devices != held.devices { next.epoch += 1 }
                try keepRevoked(next, over: held)
            }
            return book
        }
    }

    @discardableResult
    package func apply(rev: Int, devices: [DeviceRecord], from issuer: VerifiedPeer, at now: Date? = nil) throws -> Contents {
        try locked {
            let book = try readUnlocked()
            guard let mac = book.devices.first(where: { $0.id == issuer.device }), mac.kind == .mac, mac.owner,
                  mac.identityKey == issuer.identityKey else { throw TrustError.refused("devices.set from a non-owner") }
            guard rev > book.rev else { throw TrustError.staleRev }
            for record in devices { try record.validate() }
            guard Set(devices.map(\.id)).count == devices.count else { throw TrustError.invalidRecord("duplicate id") }
            let sifted = try sift(devices)
            let macs = Set(sifted.filter { $0.kind == .mac }.map(\.id))
            let kept = sifted.filter { $0.issuedBy.map(macs.contains) ?? true }.map { record in
                Self.proposal(record, over: book.devices.first { $0.id == record.id })
            }
            let next = Contents(rev: rev, devices: kept)
            try write(next, over: book)
            if let now { try vouch(issuer.device, rev: 0, at: now) }
            return next
        }
    }

    @discardableResult
    package func applyIssued(
        _ records: [DeviceRecord], removed: [DevicesWire.Removed] = [], rev: Int = 0, from issuer: VerifiedPeer, at now: Date? = nil
    ) throws -> Contents {
        try locked {
            var book = try readUnlocked()
            guard let mac = book.devices.first(where: { $0.id == issuer.device }), mac.kind == .mac, mac.owner,
                  mac.identityKey == issuer.identityKey else { throw TrustError.refused("devices.set from a non-owner") }
            if rev > 0, let last = vouches()[issuer.device]?.rev, rev < last { throw TrustError.staleRev }
            for record in records {
                guard record.issuedBy == issuer.device, record.kind != .mac, record.id != issuer.device else {
                    throw TrustError.refused("a merged record the Mac didn't issue")
                }
                try record.validate()
            }
            let ids = Set(records.map(\.id))
            guard ids.count == records.count else { throw TrustError.invalidRecord("duplicate id") }
            let sifted = try sift(records).map { record in Self.proposal(record, over: book.devices.first { $0.id == record.id }) }
            let gone = Set(removed.filter { r in r.id != issuer.device && book.devices.contains { $0.id == r.id && $0.added <= r.at } }.map(\.id))
            let present = book.devices.filter { !gone.contains($0.id) && !($0.issuedBy.map(gone.contains) ?? false) }
            let kept = present.filter { $0.issuedBy != issuer.device }
            let others = Set(kept.map(\.id))
            let devices = kept + sifted.filter { !others.contains($0.id) && !gone.contains($0.id) }
            if let now { try vouch(issuer.device, rev: rev, at: now) }
            guard devices != book.devices else { return book }
            let before = book
            book.devices = devices
            book.rev += 1
            try write(book, over: before)
            return book
        }
    }

    @discardableResult
    package func swapKey(_ id: UUID, from old: Data, to new: Data, enclave: Bool? = nil) throws -> Contents {
        try update { devices in
            guard let i = devices.firstIndex(where: { $0.id == id }), devices[i].identityKey == old else { throw TrustError.refused("changed meanwhile") }
            guard !devices.contains(where: { $0.id != id && $0.identityKey == new }) else { throw TrustError.refused("key held by another device") }
            devices[i].identityKey = new
            if let enclave { devices[i].enclaveKey = enclave }
        }
    }

    @discardableResult
    package func remove(_ id: UUID, keeping: UUID? = nil, at now: Date = Date()) throws -> Contents {
        try locked {
            var book = try readUnlocked()
            let gone = book.devices.filter { ($0.id == id || $0.issuedBy == id) && $0.id != keeping }
            guard !gone.isEmpty else { return book }
            let before = book
            book.devices.removeAll { r in gone.contains { $0.id == r.id } }
            book.rev += 1
            try write(book, over: before)
            if folder {
                let held = (try? revocations()) ?? .none
                let ids = Set(gone.map(\.id))
                var next = Revocations(epoch: held.epoch, devices: held.devices.filter { !ids.contains($0.id) })
                for record in gone {
                    next.epoch += 1
                    next.devices.append(Revoked(record, at: now, epoch: next.epoch))
                }
                try keepRevoked(next, over: held)
            }
            return book
        }
    }

    @discardableResult
    package func remove(_ id: UUID, noting now: Date) throws -> Contents {
        try locked {
            var book = try readUnlocked()
            guard let gone = book.devices.first(where: { $0.id == id }) else { return book }
            let before = book
            book.devices.removeAll { $0.id == id || $0.issuedBy == id }
            book.rev += 1
            book.removed.removeAll { $0.id == id || now.timeIntervalSince($0.at) > Removal.keptFor }
            book.removed.append(Removal(id: id, name: gone.name, kind: gone.kind, at: now, rev: book.rev))
            try write(book, over: before)
            return book
        }
    }

    @discardableResult
    package func reallow(_ device: UUID, epoch: Int, box: UUID, signature: Data, from issuer: VerifiedPeer) throws -> Revoked {
        try locked {
            let book = try readUnlocked()
            guard let mac = book.devices.first(where: { $0.id == issuer.device }), mac.kind == .mac, mac.owner,
                mac.identityKey == issuer.identityKey else { throw TrustError.refused("a re-allow from a non-owner") }
            guard let key = mac.approvalKey else { throw TrustError.refused("no approval key") }
            let held = try revocations()
            guard let gone = held.devices.first(where: { $0.id == device }) else { throw TrustError.refused("not removed here") }
            guard gone.epoch == epoch else { throw TrustError.refused("an older removal") }
            guard IdentityProof.verify(signature, over: Reallow.digest(box: box, device: device, epoch: epoch), key: key) else {
                throw TrustError.refused("signature")
            }
            var next = held
            next.devices.removeAll { $0.id == device }
            next.epoch += 1
            try keepRevoked(next, over: held)
            return gone
        }
    }

    @discardableResult
    package func reallowHere(_ device: UUID) throws -> Revoked? {
        try locked {
            let held = try revocations()
            guard let gone = held.devices.first(where: { $0.id == device }) else { return nil }
            var next = held
            next.devices.removeAll { $0.id == device }
            next.epoch += 1
            try keepRevoked(next, over: held)
            return gone
        }
    }

    package enum NodeKeyAppend: Equatable, Sendable {
        case known
        case appended(dropped: String?)
    }

    @discardableResult
    package func appendNodeKey(_ peer: VerifiedPeer, whoisUserId: Int64?, whoisTags: [String], ownUser: Int64? = nil, cap: Ability? = nil) throws -> NodeKeyAppend {
        guard peer.binding.route == Binding.Route.tailnet.rawValue, peer.nodeKey != Binding.Route.sshNodeKey else {
            throw TrustError.refused("node key off the tailnet")
        }
        var outcome = NodeKeyAppend.known
        try update { devices in
            guard let i = devices.firstIndex(where: { $0.id == peer.device }) else { throw TrustError.unknownDevice }
            let record = devices[i]
            guard record.identityKey == peer.identityKey else { throw TrustError.refused("identity key differs") }
            if record.sshOnly {
                if let ownUser {
                    guard let user = whoisUserId, whoisTags.isEmpty, user == ownUser else { throw TrustError.refused("whois") }
                    devices[i].userId = user
                } else {
                    guard let cap, cap.allows(record.abilities) else { throw TrustError.refused("whois") }
                    if whoisTags.isEmpty {
                        guard let user = whoisUserId else { throw TrustError.refused("whois") }
                        devices[i].userId = user
                    } else {
                        devices[i].tags = whoisTags
                    }
                }
                devices[i].nodeKeys = [peer.nodeKey]
                outcome = .appended(dropped: nil)
                return
            }
            let sameOwner: Bool = if let user = record.userId {
                whoisUserId == user && whoisTags.isEmpty
            } else {
                whoisUserId == nil && !whoisTags.isEmpty && Set(whoisTags) == Set(record.tags)
            }
            guard sameOwner else { throw TrustError.refused("whois") }
            guard !record.nodeKeys.contains(peer.nodeKey) else { return }
            var keys = record.nodeKeys + [peer.nodeKey]
            let dropped = keys.count > DeviceRecord.maxNodeKeys ? keys.removeFirst() : nil
            devices[i].nodeKeys = keys
            outcome = .appended(dropped: dropped)
        }
        return outcome
    }

    private func readUnlocked() throws -> Contents { folder ? try readFolder() : try readFile() }

    private func write(_ book: Contents, over before: Contents) throws {
        guard folder else { return try PrivateFile.write(try TrustJSON.encoder().encode(book), to: url) }
        let old = Dictionary(before.devices.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for record in book.devices where old[record.id] != record {
            try PrivateFile.write(try TrustJSON.encoder().encode(record), to: recordFile(record.id))
        }
        let ids = Set(book.devices.map(\.id))
        for id in old.keys where !ids.contains(id) {
            if unlink(recordFile(id).path) != 0 && errno != ENOENT { throw TrustError.io("remove \(errno)") }
        }
        try PrivateFile.write(try TrustJSON.encoder().encode(RevFile(rev: book.rev)), to: revFile)
    }

    private func locked<T>(_ mode: Int32 = LOCK_EX, _ body: () throws -> T) throws -> T {
        let path: String
        if folder {
            try PrivateFile.folder(url)
            path = url.appendingPathComponent(".lock").path
        } else {
            try PrivateFile.folder(url.deletingLastPathComponent())
            path = url.path + ".lock"
        }
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TrustError.io("lock \(errno)") }
        defer { close(fd) }
        guard flock(fd, mode) == 0 else { throw TrustError.io("flock \(errno)") }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

package enum PrivateFile {
    package static func read(_ url: URL) throws -> Data? {
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw TrustError.io("stat \(errno)")
        }
        guard info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { throw TrustError.io("\(url.lastPathComponent) is not private") }
        do {
            return try Data(contentsOf: url)
        } catch {
            throw TrustError.io("read \(url.lastPathComponent)")
        }
    }

    package static func write(_ data: Data, to url: URL) throws {
        try folder(url.deletingLastPathComponent())
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp").path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw TrustError.io("create \(errno)") }
        var ok = data.withUnsafeBytes { raw -> Bool in
            var done = 0
            while done < raw.count {
                let n = Glue.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                done += n
            }
            return true
        }
        ok = ok && fsync(fd) == 0
        close(fd)
        guard ok, rename(temp, url.path) == 0 else {
            unlink(temp)
            throw TrustError.io("write \(url.lastPathComponent)")
        }
    }

    package static func folder(_ url: URL) throws {
        if mkdir(url.path, 0o700) != 0 && errno != EEXIST {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
    }
}

private enum Glue {
    static func write(_ fd: Int32, _ buf: UnsafeRawPointer, _ count: Int) -> Int {
        #if canImport(Darwin)
        Darwin.write(fd, buf, count)
        #elseif canImport(Glibc)
        Glibc.write(fd, buf, count)
        #else
        Musl.write(fd, buf, count)
        #endif
    }
}

package struct Removal: Codable, Equatable, Sendable {
    package var id: UUID
    package var name: String
    package var kind: NodeKind
    package var at: Date
    package var rev: Int

    package static let keptFor: TimeInterval = 90 * 86_400

    package init(id: UUID, name: String, kind: NodeKind, at: Date, rev: Int) {
        self.id = id
        self.name = name
        self.kind = kind
        self.at = at
        self.rev = rev
    }

    package var wire: DevicesWire.Removed { .init(id: id, at: at) }
}

package struct Revoked: Codable, Equatable, Sendable {
    package var id: UUID
    package var name: String
    package var kind: NodeKind
    package var issuedBy: UUID?
    package var added: Date
    package var at: Date
    package var epoch: Int

    package static let most = 256

    package init(_ record: DeviceRecord, at: Date, epoch: Int) {
        id = record.id
        name = record.name
        kind = record.kind
        issuedBy = record.issuedBy
        added = record.added
        self.at = at
        self.epoch = epoch
    }

    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        kind = try c.decode(NodeKind.self, forKey: .kind)
        issuedBy = try c.decodeIfPresent(UUID.self, forKey: .issuedBy)
        added = try c.decode(Date.self, forKey: .added)
        at = try c.decode(Date.self, forKey: .at)
        epoch = try c.decodeIfPresent(Int.self, forKey: .epoch) ?? 0
    }

    package func blocks(_ record: DeviceRecord) -> Bool { record.id == id }

    package var wire: DevicesWire.Removed { .init(id: id, at: at, epoch: epoch) }
}
