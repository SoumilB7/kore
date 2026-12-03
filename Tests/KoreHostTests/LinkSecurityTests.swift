import Foundation
import KoreNet
import KoreTrust
import Testing

@testable import KoreHost
@testable import LinkProtocol

/// Link security (0.3.12, Edge Cases' link-security.md) on the box's side: each finding's
/// refusal, over the link as a device would meet it.
@Suite("kore-host link security", .serialized)
@MainActor
struct LinkSecurityTests {
    func up(_ rig: NetRig, _ device: Device) async throws -> Dialled {
        let dialled = try rig.dial(device)
        try await dialled.until { dialled.types.contains("snapshot") || dialled.closed != nil }
        #expect(dialled.up, "\(dialled.closed ?? "")")
        return dialled
    }

    /// A record as an older box or Mac left it in the book: `abilities` past its kind's cap.
    func allowGreedy(_ rig: NetRig, _ device: Device, _ abilities: Ability) throws {
        var record = rig.record(device, owner: false)
        record.abilities = abilities
        try rig.store.book.update { $0.append(record) }
    }

    // MARK: RC2, kind caps

    /// LS1-2: whatever a record says, a box's abilities are its kind's cap (read), and a phone's
    /// read+ask: what `LinkClient` checks on every command. (A box can't open a link at all,
    /// PolicyTable's row; this holds if that ever changes.)
    @Test func aRecordsAbilitiesStopAtItsKindsCap() {
        var record = DeviceRecord(
            id: UUID(), name: "box-2", kind: .box, abilities: [.read, .ask, .run], identityKey: SoftwareIdentity().publicKey, nodeKeys: ["nodekey:b"],
            userId: 7, fqdn: "b.", added: Date())
        #expect(record.allowed == [.read] && GrantControl(record.allowed) == .watch)
        record.kind = .phone
        #expect(record.allowed == [.read, .ask] && GrantControl(record.allowed) == .act)
        record.kind = .mac
        #expect(GrantControl(record.allowed) == .full)
    }

    /// LS3-5: a phone whose record says run stops at read+ask: a full-control verb is refused.
    @Test func aPhoneWithRunInItsRecordStopsAtAsk() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let phone = Device("pixel", kind: .phone)
        try allowGreedy(rig, phone, [.read, .ask, .run])
        let dialled = try await up(rig, phone)
        try dialled.send(UsageWire.Since(id: "u1", cursor: 0))
        // Answered either way (a refusal is an empty page): the journal says which.
        try await dialled.until { dialled.decoded(UsageWire.Page.self).contains { $0.id == "u1" } }
        let me = phone.id.uuidString.lowercased()
        #expect(journal.audit("denied").contains { $0.contains(me) && $0.contains("kind=usage.since") })
    }

    /// LS3-10: a Mac that isn't an owner (one `kore-host devices allow` let in without `--owner`)
    /// keeps `run`, which its link needs, but only reads and asks: no build pushed, no Full access.
    @Test func aMacThatIsntAnOwnerOnlyReadsAndAsks() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        rig.rig.host.updateSpawn = { _, _ in Issue.record("spawned"); return nil }
        let owner = Device("mac"), second = Device("mac-2")
        try rig.allow(owner)
        try rig.allow(second, owner: false)
        let held = try #require(try rig.store.book.record(second.id))
        #expect(held.abilities.allows(.run) && !held.owner)
        #expect(LinkClient.clamped(.full, held, stale: false) == .act)
        #expect(LinkClient.clamped(.full, try #require(try rig.store.book.record(owner.id)), stale: false) == .full)
        let dialled = try await up(rig, second)
        try dialled.send(UpdateWire.Push(id: "p1", version: "99.0.0", commit: nil, by: second.name))
        try await dialled.until { !dialled.decoded(UpdateWire.Result.self).isEmpty }
        #expect(dialled.decoded(UpdateWire.Result.self).first?.line == "Putting a build on this box needs a Mac with full control.")
        #expect(!dialled.types.contains(UpdateWire.get))
    }

    /// LS3-6: a device book the box can't read lets nothing through on a guess: the link ends
    /// with `unreadable`, said in the journal; vouches it can't read count as stale.
    @Test func anUnreadableBookEndsTheLink() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let journal = Journal()
        let owner = Device("mac")
        try rig.allow(owner)
        let dialled = try await up(rig, owner)
        let file = rig.rig.paths.devices.appendingPathComponent(owner.id.uuidString.lowercased() + ".json")
        #expect(chmod(file.path, 0o644) == 0)
        try dialled.send(UsageWire.Since(id: "u1", cursor: 0))
        try await dialled.until { dialled.closed != nil }
        #expect(dialled.closed?.contains("unreadable") == true, "\(dialled.closed ?? "")")
        #expect(journal.lines.contains { $0.hasPrefix("device list unreadable") && $0.contains(owner.id.uuidString.lowercased()) })
        #expect(chmod(file.path, 0o600) == 0)
        // Vouches: none read as not stale; a file that's there but unreadable as stale.
        #expect(!rig.store.stale(at: rig.clock.now))
        let vouches = rig.rig.paths.devices.appendingPathComponent("vouches.json")
        try PrivateFile.write(Data("not json".utf8), to: vouches)
        #expect(rig.store.stale(at: rig.clock.now))
    }

    /// LS1-7: `kore-host devices allow` refuses a device that never said its kind, and never
    /// makes an owner Mac (a Mac owns a box by claiming it).
    @Test func theCLIsAllowRefusesAnUnknownKindAndMakesNoOwner() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let store = DeviceStore(paths: rig.paths)
        let now = Date()
        let blank = PendingDevice(
            nodeKey: "nodekey:x", device: UUID(), name: "who", kind: nil, identityKey: SoftwareIdentity().publicKey, userId: 7, tags: [],
            fqdn: "who.tail.ts.net.", login: "me@example.com", at: now)
        let mac = PendingDevice(
            nodeKey: "nodekey:m", device: UUID(), name: "mac-2", kind: .mac, identityKey: SoftwareIdentity().publicKey, userId: 7, tags: [],
            fqdn: "mac-2.tail.ts.net.", login: "me@example.com", at: now)
        store.notePending(blank, at: now)
        store.notePending(mac, at: now)
        let blankId = try #require(blank.device), macId = try #require(mac.device)
        #expect(throws: DeviceStore.StoreError.noKind("who")) { try store.allow(blankId.uuidString, at: now) }
        #expect(try store.book.record(blankId) == nil)
        let allowed = try store.allow(macId.uuidString, at: now)
        #expect(allowed.kind == .mac && allowed.owner == false)
        #expect(!store.claimed)
        // `--owner`, typed on the box on purpose: a declared Mac only.
        store.notePending(mac, at: now)
        #expect(try store.allow(macId.uuidString, owner: true, at: now).owner && store.claimed)
    }

    // MARK: RC7, pushed builds

    /// LS4-9: the unsigned build a Mac pushed is in the welcome (Devices says so), and once that
    /// Mac is removed from the box the latest signed release replaces it, at once.
    @Test func aRemovedMacsUnsignedBuildGivesWayToTheRelease() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let host = rig.rig.host
        var spawned: [[String]] = []
        host.updateSpawn = { arguments, _ in
            spawned.append(arguments)
            return nil
        }
        let owner = Device("mac"), second = Device("mac-2")
        try rig.allow(owner)
        try rig.allow(second, owner: false)
        var state = UpdateState()
        state.pushed = UpdateState.Pushed(
            from: "0.0.1", to: HostVersion.string, by: "mac-2", at: rig.clock.now, unsigned: true, device: second.id.uuidString.lowercased())
        state.save(rig.rig.paths)
        #expect(host.welcome(control: .full).host.unsignedBy == "mac-2")
        // Still allowed: it stays.
        host.dropRevokedBuild()
        #expect(spawned.isEmpty)
        // Its Mac removes it here: the release goes in.
        let dialled = try await up(rig, owner)
        try dialled.sendRaw(DevicesWire.encode(DevicesWire.Set(id: "s1", rev: 9, records: [rig.record(owner)])))
        try await dialled.until { !dialled.decoded(DevicesWire.Result.self).isEmpty }
        #expect(dialled.decoded(DevicesWire.Result.self).first?.ok == true, "\(dialled.decoded(DevicesWire.Result.self))")
        #expect(try rig.store.book.record(second.id) == nil)
        try await dialled.until { !spawned.isEmpty }
        #expect(spawned == [["update", "--force", "--now", "--by", "a release (mac-2 was removed)"]])
        // Once per daemon.
        host.dropRevokedBuild()
        #expect(spawned.count == 1)
    }

    // MARK: RC3, removals that reach

    /// The owner Mac's merge, as a 0.3.12 Mac sends it to a `devices.vouch` box.
    func merge(_ owner: Dialled, _ id: String, rev: Int, records: [DeviceRecord], removed: [DevicesWire.Removed] = []) async throws -> DevicesWire.Result {
        let before = owner.decoded(DevicesWire.Result.self).count
        try owner.sendRaw(DevicesWire.encode(DevicesWire.Set(id: id, rev: rev, records: records, merge: true, removed: removed)))
        try await owner.until { owner.decoded(DevicesWire.Result.self).count > before }
        return try #require(owner.decoded(DevicesWire.Result.self).last)
    }

    /// LS4-2: a second Mac removed on the owner Mac leaves every box that hears it (a merge's
    /// `removed`), with the phones it allowed; its live link ends at once. A device allowed again
    /// after its removal stays.
    @Test func aSecondMacRemovedOnTheOwnerMacLeavesTheBox() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let owner = Device("mac"), second = Device("mac-2"), its = Device("tablet", kind: .phone)
        try rig.allow(owner)
        try rig.allow(second)
        try rig.store.book.update { $0.append(rig.record(its, issuedBy: second.id)) }
        #expect(rig.rig.host.welcome(control: .full).caps.contains(DevicesWire.vouchCap))
        let ownerLink = try await up(rig, owner)
        let secondLink = try await up(rig, second)
        let result = try await merge(ownerLink, "m1", rev: 4, records: [], removed: [.init(id: second.id, at: rig.clock.now)])
        #expect(result.ok)
        #expect(try rig.store.book.record(second.id) == nil && rig.store.book.record(its.id) == nil)
        try await secondLink.until { secondLink.closed != nil }
        // Allowed again after that removal (a later `added`): the same note doesn't take it.
        rig.clock.advance(60)
        try rig.allow(second)
        _ = try await merge(ownerLink, "m2", rev: 5, records: [], removed: [.init(id: second.id, at: rig.clock.now.addingTimeInterval(-60))])
        #expect(try rig.store.book.record(second.id) != nil)
        // Never the Mac sending it.
        _ = try await merge(ownerLink, "m3", rev: 6, records: [], removed: [.init(id: owner.id, at: rig.clock.now)])
        #expect(try rig.store.book.record(owner.id) != nil)
    }

    /// LS4-5: a merge carries the Mac's book rev: an older one landing late (another route, a
    /// redial) is refused and changes nothing; an older Mac's (rev 0) isn't compared.
    @Test func aLateOlderMergeIsRefused() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        let link = try await up(rig, mac)
        let allowed = rig.record(phone, issuedBy: mac.id)
        #expect(try await merge(link, "a", rev: 7, records: []).ok)
        let late = try await merge(link, "b", rev: 6, records: [allowed])
        let notAdded = try rig.store.book.record(phone.id)
        #expect(!late.ok && notAdded == nil)
        #expect(try await merge(link, "c", rev: 0, records: [allowed]).ok)
        #expect(try rig.store.book.record(phone.id) != nil)
    }

    /// LS4-6: `kore-host devices remove` pokes the daemon: the removed device's live link ends
    /// now, not at its next command (a phone following a chat sends none).
    @Test func aRemovalAtTheBoxEndsTheLiveLinkAtOnce() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let mac = Device("mac"), phone = Device("pixel", kind: .phone)
        try rig.allow(mac)
        try rig.store.book.update { $0.append(rig.record(phone, issuedBy: mac.id)) }
        let link = try await up(rig, phone)
        _ = try rig.store.remove(phone.id.uuidString)
        rig.rig.host.devicesChanged()
        try await link.until { link.closed != nil }
        #expect(link.closed?.contains("revoked") == true)
    }

    /// The one key swap (an SSH re-key, Tokens' handover): only from the key held now, never to a
    /// key another device holds, the rev raised; a replay of the same swap is refused.
    @Test func aKeySwapIsComparedAndNeverReplays() throws {
        let rig = try HostRig()
        defer { rig.finish() }
        let book = DeviceStore(paths: rig.paths).book
        let a = SoftwareIdentity(), b = SoftwareIdentity(), other = SoftwareIdentity()
        let mac = DeviceRecord(
            id: UUID(), name: "mac", kind: .mac, abilities: [.read, .ask, .run], owner: true, identityKey: a.publicKey, nodeKeys: ["nodekey:m"], userId: 7,
            fqdn: "m.", added: Date())
        let phone = DeviceRecord(
            id: UUID(), name: "pixel", kind: .phone, abilities: [.read, .ask], identityKey: other.publicKey, nodeKeys: ["nodekey:p"], userId: 7, fqdn: "p.",
            added: Date())
        try book.update { $0 = [mac, phone] }
        let rev = try book.read().rev
        #expect(throws: TrustError.self) { try book.swapKey(mac.id, from: a.publicKey, to: other.publicKey) }
        #expect(try book.swapKey(mac.id, from: a.publicKey, to: b.publicKey).rev == rev + 1)
        #expect(try book.record(mac.id)?.identityKey == b.publicKey)
        #expect(throws: TrustError.self) { try book.swapKey(mac.id, from: a.publicKey, to: b.publicKey) }
    }
}
