import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// The devices this one trusts, read on every call (a revoke holds from the next command on, like
/// `GrantStore.current`), changed under a lock, its `rev` raised on every change so offline peers
/// catch up by comparing revs. Kept as one 0600 JSON file (a Mac, a phone), or as a 0700 folder
/// of `<id>.json` records plus `rev.json` (a box's `devices/`, phase 18 §4), where a command's
/// check reads its one record.
package struct DeviceBook: Sendable {
    /// The book's file, or (folder form) its folder.
    package let url: URL
    package let folder: Bool

    package init(url: URL) {
        self.url = url
        folder = false
    }

    /// The folder form: `<id>.json` per device, `rev.json` for the rev.
    package init(folder: URL) {
        url = folder
        self.folder = true
    }

    private var revFile: URL { url.appendingPathComponent("rev.json") }

    /// When each owner Mac last vouched for this book, and the rev of its set (a merge's rev is
    /// the Mac's own book rev).
    private var vouchFile: URL { folder ? url.appendingPathComponent("vouches.json") : url.deletingPathExtension().appendingPathExtension("vouches.json") }

    /// A box only lets phones read when no owner Mac has vouched for its book for this long
    /// (0.3.12): a removal made on a Mac that couldn't reach it then holds at most this long.
    package static let vouchFor: TimeInterval = 72 * 3600

    /// A box's welcome cap to a phone it only lets read for that reason (N3-1): the phone says why,
    /// and its one raise there is removing a lost Mac.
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

    /// Each owner Mac's last vouch, by device id; none when the file can't be read.
    package func vouches() -> [UUID: Vouch] { (try? readVouches()) ?? [:] }

    /// Each owner Mac's last vouch; a file that's there but can't be read throws (LS3-6).
    package func readVouches() throws -> [UUID: Vouch] {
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

    /// The latest vouch of an owner Mac the book still holds; nil when none has vouched (an
    /// older Mac's box: nothing is limited for it). A book or vouches it can't read throws.
    package func vouched() throws -> Date? {
        let book = try read()
        let owners = Set(book.devices.filter { $0.kind == .mac && $0.owner }.map(\.id))
        return try readVouches().filter { owners.contains($0.key) }.map(\.value.at).max()
    }

    /// 0.3.13 (H1): the devices removed on this box itself (its console, a phone's removal of a
    /// lost Mac), which no owner Mac's push brings back (`Revoked`). 0.3.14 (S5): ordered by the
    /// box's own revocation epoch, never by a Mac's clock.
    private var revokedFile: URL { folder ? url.appendingPathComponent("revoked.json") : url.deletingPathExtension().appendingPathExtension("revoked.json") }

    /// What `revoked.json` holds: the box's revocation epoch (raised by every revocation and every
    /// re-allow made here, never lowered) and the devices kept out.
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
                // 0.3.13's: no epochs yet; each removal gets one, in the order kept.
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

    /// The devices removed here that a push may not bring back; a file that's there but can't be
    /// read throws, so a push then takes nothing.
    package func revoked() throws -> [Revoked] { try revocations().devices }

    /// The box's revocation epoch and the devices it keeps out.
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

    /// A push's records less those removed here: a push proposes, it never brings one back, whoever
    /// sends it and whatever its `added` says. Only the owner's re-allow does (`reallow`, or an
    /// allow on the box's console).
    private func sift(_ records: [DeviceRecord]) throws -> [DeviceRecord] {
        let held = try revoked()
        return records.filter { r in !held.contains { $0.blocks(r) } }
    }

    /// M10 (S5): a pushed record is a proposal. A device new here is taken as proposed, less what
    /// only the box holds; one known here keeps what the box learned or decided itself: its
    /// identity key (a handover, a console or SSH re-key), the enclave mark, the node keys seen
    /// here, the WhoIs owner, the approval key, when it was last seen. The pushing Mac's view of
    /// those is never newer than the box's.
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
        /// 0.3.12 (a Mac's book): the devices removed here lately, which its pushes carry to the
        /// boxes (`DevicesWire.Set.removed`) until they're older than `Removal.keptFor`.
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

    /// The book as it is on disk now; empty at rev 0 before the first write.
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

    /// One device's record; the folder form reads just its file (each command's check).
    package func record(_ id: UUID) throws -> DeviceRecord? {
        if folder { return try readRecord(id) }
        return try read().devices.first { $0.id == id }
    }

    /// The device a node key belongs to.
    package func record(nodeKey: String) throws -> DeviceRecord? { try read().devices.first { $0.nodeKeys.contains(nodeKey) } }

    /// Changes the devices under the book's lock; the rev rises once when they changed.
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
            // A device allowed here again (the console's allow) is no longer kept out: a newer
            // generation, past every revocation before it.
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

    /// `devices.set{rev, records}`: taken only from an owner Mac this book already trusts, and only
    /// when newer than what's here.
    @discardableResult
    package func apply(rev: Int, devices: [DeviceRecord], from issuer: VerifiedPeer, at now: Date? = nil) throws -> Contents {
        try locked {
            let book = try readUnlocked()
            guard let mac = book.devices.first(where: { $0.id == issuer.device }), mac.kind == .mac, mac.owner,
                  mac.identityKey == issuer.identityKey else { throw TrustError.refused("devices.set from a non-owner") }
            guard rev > book.rev else { throw TrustError.staleRev }
            for record in devices { try record.validate() }
            guard Set(devices.map(\.id)).count == devices.count else { throw TrustError.invalidRecord("duplicate id") }
            // Removed here: never brought back by a set, only by the owner's re-allow (H1, S5).
            let sifted = try sift(devices)
            // Records the set's Macs didn't issue stay out: a Mac gone takes what it issued.
            let macs = Set(sifted.filter { $0.kind == .mac }.map(\.id))
            // Each record a proposal (M10): what the box holds of one it knows stays the box's.
            let kept = sifted.filter { $0.issuedBy.map(macs.contains) ?? true }.map { record in
                Self.proposal(record, over: book.devices.first { $0.id == record.id })
            }
            let next = Contents(rev: rev, devices: kept)
            try write(next, over: book)
            if let now { try vouch(issuer.device, rev: 0, at: now) }
            return next
        }
    }

    /// `devices.set{merge}` (phase 18 step 5b): the records an owner Mac issued (its phones) become
    /// these; every other record stays. A record of another issuer, or a Mac, can't be set so. A
    /// device another owner Mac issued first (a phone allowed on two Macs) stays that Mac's: its
    /// copy here is left out, and the rest of the set still applies.
    /// 0.3.12: `removed` (devices the Mac removed, any kind or issuer, never itself) go first,
    /// each with what it issued, unless added after its removal; `rev` (the Mac's book rev, 0 from
    /// an older Mac) is never lower than the last taken from it; and the set, changed or not, is
    /// that Mac's vouch for the book at `now`.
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
            // Removed here (the box's console, a stolen phone): never brought back by a push, only
            // by the owner's re-allow (H1, S5). Each record a proposal (M10).
            let sifted = try sift(records).map { record in Self.proposal(record, over: book.devices.first { $0.id == record.id }) }
            // What it removed, and what a removed Mac issued: never the Mac sending this.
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

    /// One device's identity key, `old` to `new`, in place (a Mac's SSH re-key, or a signed key
    /// handover): refused when its key isn't `old` any more (changed meanwhile, or a replay) or
    /// another record holds `new`. The rev rises.
    /// `enclave`: the record's `enclaveKey` set with it, in the same write (a handover marks it).
    @discardableResult
    package func swapKey(_ id: UUID, from old: Data, to new: Data, enclave: Bool? = nil) throws -> Contents {
        try update { devices in
            guard let i = devices.firstIndex(where: { $0.id == id }), devices[i].identityKey == old else { throw TrustError.refused("changed meanwhile") }
            guard !devices.contains(where: { $0.id != id && $0.identityKey == new }) else { throw TrustError.refused("key held by another device") }
            devices[i].identityKey = new
            if let enclave { devices[i].enclaveKey = enclave }
        }
    }

    /// Removes a device, and with a Mac every record it issued (but `keeping`). On a box (the
    /// folder form) each is revoked here too: no owner Mac's push brings it back (H1).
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
                // An unreadable file is started again, not left: a removal must hold.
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

    /// A Mac's removal (0.3.12): the device goes, with what it issued, and is noted in `removed`
    /// at the rev it went at (the boxes are told until they've taken that rev). Notes older than
    /// `Removal.keptFor` go.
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

    /// The owner's re-allow of a device removed here (S5, INV-15): signed by an owner Mac's
    /// approval key (Touch ID there) over this box, the device and the epoch of its removal, the
    /// one it saw. A replay after a later removal names an older epoch and is refused; taken, the
    /// device is no longer kept out (the Mac's next push brings its record), and the box's epoch
    /// rises: a newer generation.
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

    /// The console's re-allow (`kore-host devices allow`, the owner at the box): no longer kept
    /// out, the epoch raised.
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
        /// Appended; `dropped` is the oldest key let go to keep three.
        case appended(dropped: String?)
    }

    /// A node key the device signed a binding with (rotation): kept only after the identity proof
    /// and a fresh WhoIs of the same user (or the same tags); the last three are kept. A WhoIs
    /// failure (no user, no tags) refuses, and the SSH route's `"ssh"` is never appended. A device
    /// enrolled over SSH (no user yet) takes its first node key only from a WhoIs of `ownUser`,
    /// this device's own Tailscale user, and is that user's from then on. On a tagged device
    /// (`ownUser` nil) it takes it when Kore's app capability in that WhoIs (`cap`) allows the
    /// record's abilities, and is that WhoIs's tags' (or user's) from then on.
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

    /// The file form: written whole. The folder form: changed records written, gone ones removed,
    /// then the rev (a reader holds the shared lock, so it never sees half).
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

    /// Runs `body` holding a `flock` (exclusive unless asked) on the book's lock file (other
    /// processes too).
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

/// Files only this user reads: made 0600 in a 0700 folder, replaced whole by rename after fsync,
/// refused when someone else owns them or others can read them.
package enum PrivateFile {
    /// The file's bytes; nil when there's none.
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

    /// Makes the folder 0700 when it's missing.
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

/// A device a Mac removed (`DeviceBook.Contents.removed`): what it was, when, and the book's rev
/// once it was gone.
package struct Removal: Codable, Equatable, Sendable {
    package var id: UUID
    package var name: String
    package var kind: NodeKind
    package var at: Date
    package var rev: Int

    /// How long a Mac keeps telling its boxes.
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

/// A device removed on a box itself (0.3.13, H1): an owner Mac that still holds it pushes it
/// back, so the box keeps it out until the owner allows it again (S5): a re-allow signed with an
/// owner Mac's approval key naming this removal's `epoch`, or an allow on the box's console.
package struct Revoked: Codable, Equatable, Sendable {
    package var id: UUID
    package var name: String
    package var kind: NodeKind
    package var issuedBy: UUID?
    /// The removed record's `added`, as its Mac set it.
    package var added: Date
    /// When it was removed here (this box's clock: shown, never compared with a Mac's).
    package var at: Date
    /// The box's revocation epoch this removal raised it to: what a re-allow names.
    package var epoch: Int

    /// The most a box keeps, oldest let go first.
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

    /// Whether `record` is this device: kept out whatever its `added` says (a Mac's clock), until
    /// the owner re-allows it.
    package func blocks(_ record: DeviceRecord) -> Bool { record.id == id }

    package var wire: DevicesWire.Removed { .init(id: id, at: at, epoch: epoch) }
}
