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

    /// LS1-2: a box whose record says run (as an older Mac's Allow made it) only reads: a raw
    /// chat call is refused.
    @Test func aBoxWithRunInItsRecordOnlyReads() async throws {
        let rig = try await NetRig.make()
        defer { rig.finish() }
        let other = Device("box-2", kind: .box)
        try allowGreedy(rig, other, [.read, .ask, .run])
        let hc = try #require(rig.rig.host.newChat(folder: rig.rig.folder.path, provider: "claude", modelId: "haiku"))
        let dialled = try await up(rig, other)
        try dialled.send(ChatCall(id: "x1", chatId: hc.id, command: .send(text: "hi", files: [], queued: nil, id: "m1")))
        try await dialled.until { !dialled.decoded(ChatCallResult.self).isEmpty }
        #expect(dialled.decoded(ChatCallResult.self).first?.code == .deniedControl)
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
        try await dialled.until { !journal.audit("denied").isEmpty || !dialled.decoded(UsageWire.Page.self).isEmpty }
        #expect(dialled.decoded(UsageWire.Page.self).isEmpty)
        #expect(journal.audit("denied").contains { $0.contains("kind=usage.since") })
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
}
