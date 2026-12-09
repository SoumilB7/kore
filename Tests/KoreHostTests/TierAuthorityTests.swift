import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14, S1's rest (Edge Cases' rev 3 review M1–M3, the opener row): the tier's version is kept
/// where an older box can't strip it; once a client names a version, none comes back without one;
/// a lower counts only once it's saved; the box keeps openers, and an older Mac's aren't taken.
@Suite("kore-host, a tier's authority survives downgrades and failed saves", .serialized, .ownClock)
@MainActor
struct TierAuthorityTests {
    let kit = HostArsenalTests()
    typealias Made = HostArsenalTests.Made

    static func soon() -> Int64 { Int64((Date().timeIntervalSince1970 + 3600) * 1000) }

    func dir(_ rig: HostRig, _ hc: HostChat) -> URL { rig.paths.chats.appendingPathComponent(hc.id) }

    /// meta.json as an older box leaves it: `change` applied to its fields.
    func olderBoxWrites(_ rig: HostRig, _ hc: HostChat, _ change: (inout [String: Any]) -> Void) throws {
        let url = dir(rig, hc).appendingPathComponent("meta.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        change(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    // MARK: M1: authority.json

    /// A 0.3.12 box strips the version from meta and a 0.3.13 one never had authority.json: the
    /// version and the box's word on it stand after the next upgrade; a tier the older box changed
    /// counts as the box's own; a tier with no version anywhere gets 1, as the box's.
    @Test func aDowngradeCantStripTheTiersVersion() async throws {
        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(target.id, .setArsenal("drive", rev: target.record.arsenalRev ?? 0)).ok)
        #expect(try await client.call(target.id, .setArsenal("own")).ok)
        let rev = try #require(target.record.arsenalRev)
        #expect(FileManager.default.fileExists(atPath: dir(rig, target).appendingPathComponent(HostChat.authorityFile).path))

        // Downgraded to 0.3.12 and back, the tier untouched: its version and the box's word kept.
        try olderBoxWrites(rig, target) { $0["arsenalRev"] = nil; $0["arsenalByBox"] = nil }
        let back = try #require(HostChat.load(dir(rig, target)))
        #expect(back.record.arsenal == "own" && back.record.arsenalRev == rev && back.record.arsenalByBox == true && back.versioned == true)

        // The older box changed it meanwhile (a Mac's memory won there): kept as it kept it, and
        // counted as the box's own, on a newer version.
        try olderBoxWrites(rig, target) { $0["arsenal"] = "watch"; $0["arsenalRev"] = nil; $0["arsenalByBox"] = nil }
        let changed = try #require(HostChat.load(dir(rig, target)))
        #expect(changed.record.arsenal == "watch" && (changed.record.arsenalRev ?? 0) > rev && changed.record.arsenalByBox == true)
        // Loading wrote the authority again: a second load agrees with the first.
        let again = try #require(HostChat.load(dir(rig, target)))
        #expect(again.record.arsenalRev == changed.record.arsenalRev && again.record.arsenal == "watch")

        // A record from before any version: a tier and no authority gets 1, set by the box.
        try FileManager.default.removeItem(at: dir(rig, target).appendingPathComponent(HostChat.authorityFile))
        try olderBoxWrites(rig, target) { $0["arsenal"] = "drive"; $0["arsenalRev"] = nil; $0["arsenalByBox"] = nil }
        let old = try #require(HostChat.load(dir(rig, target)))
        #expect(old.record.arsenal == "drive" && old.record.arsenalRev == 1 && old.record.arsenalByBox == true)
        #expect(rig.host.tierSaid("device", until: Self.soon(), rev: nil, old) != nil && old.record.arsenal == "drive")
        #expect(rig.host.tierSaid(nil, until: nil, rev: nil, old) == nil && old.record.arsenal == nil)
    }

    // MARK: M2: versioned, for good

    /// Once a client names a version, a raise naming none is refused, even over a raise of its
    /// own (which a 0.3.13 box let through), and after a restart; a lower naming none still goes.
    @Test func aVersionedChatTakesNoVersionlessRaise() async throws {
        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        // Never versioned: an older Mac's raise goes, as before.
        #expect(try await client.call(target.id, .setArsenal("watch")).ok && target.arsenal == "watch")
        #expect(target.versioned == nil && target.record.arsenalByBox == nil)
        // A raise on the version seen: the chat is versioned from now on.
        #expect(try await client.call(target.id, .setArsenal("own", rev: target.record.arsenalRev)).ok && target.arsenal == "own")
        #expect(target.versioned == true && target.record.arsenalByBox == nil)
        let old = try await client.call(target.id, .setArsenal("drive"))
        #expect(!old.ok && old.code == .conflict && target.arsenal == "own", "\(old)")
        // After a restart too.
        let back = try #require(HostChat.load(dir(rig, target)))
        #expect(back.versioned == true)
        #expect(rig.host.tierSaid("drive", until: nil, rev: nil, back) != nil && back.record.arsenal == "own")
        #expect(rig.host.tierSaid("watch", until: nil, rev: nil, back) == nil && back.record.arsenal == "watch")
    }

    // MARK: M3: a lower counts once saved

    /// A lower the box can't save: kept here at once, answered `.busy` (owed), its line on the
    /// meta, every raise refused, a Stop all owed too; once saved, all clear. A raise that can't be
    /// saved doesn't stay.
    @Test func aLowerCountsOnlyOnceSaved() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(target.id, .setArsenal("drive", rev: target.record.arsenalRev ?? 0)).ok)
        let write = HostChat.write
        defer { HostChat.write = write }
        let held = dir(rig, target).path + "/"
        let failing = SaveFails()
        HostChat.write = { data, url in
            if failing.on, url.path.hasPrefix(held) { throw CocoaError(.fileWriteNoPermission) }
            try write(data, url)
        }

        let lower = try await client.call(target.id, .setArsenal("watch"))
        #expect(!lower.ok && lower.code == .busy, "\(lower)")
        #expect(target.arsenal == "watch" && target.lowerHeld != nil)
        #expect(HostMeta.meta(target, raise: true).arsenalUnavailable == HostChat.heldLine)
        let raise = try await client.call(target.id, .setArsenal("own", rev: target.record.arsenalRev))
        #expect(!raise.ok && raise.code == .conflict && target.arsenal == "watch", "\(raise)")
        // Said again while held: still owed.
        #expect(try await client.call(target.id, .setArsenal("watch")).code == .busy)
        // A Stop all stops it at once, and is owed while anything is held.
        rig.host.arsenalSaid("own", hc)
        var stopped: LinkMessage.Result?
        if let now = rig.host.apply(.control(.arsenalStopAll, ControlArgs()), id: "s1", control: .full, reply: { stopped = $0 }) { stopped = now }
        #expect(stopped?.ok == false && stopped?.code == .busy && hc.arsenal == nil && target.arsenal == nil)

        // Saved at last: the line goes, raises on the version seen go again.
        failing.on = false
        target.retryHeld()
        #expect(target.lowerHeld == nil && HostMeta.meta(target, raise: true).arsenalUnavailable == nil)
        #expect(try await client.call(target.id, .setArsenal("own", rev: target.record.arsenalRev)).ok && target.arsenal == "own")
        #expect(try #require(HostChat.load(dir(rig, target))).record.arsenal == "own")

        // A raise that can't be saved isn't kept: back as it was, held as a lower.
        failing.on = true
        let unsaved = try await client.call(target.id, .setArsenal("drive", rev: target.record.arsenalRev))
        #expect(!unsaved.ok && target.arsenal == "own" && target.lowerHeld != nil, "\(unsaved)")
        failing.on = false
        target.retryHeld()
        let reloaded = try #require(HostChat.load(dir(rig, target)))
        #expect(target.lowerHeld == nil && reloaded.record.arsenal == "own")
    }

    // MARK: Opener writes (box-openers)

    /// The box keeps openers: a Mac from before 0.3.14 (no `box-openers`) saying the one it
    /// remembers changes nothing and is journaled; a current Mac's change is taken.
    @Test func anOlderMacsOpenerIsntTaken() async throws {
        let made = Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        let journal = Journal()
        let older = try GrantStore(rig.paths.grants).allow("old-laptop", control: .full, socket: rig.paths.socket)
        let old = try await StreamClient(rig, grant: older, caps: nil)
        defer { old.close() }
        #expect(target.record.opener == nil)
        #expect(try await old.call(target.id, .setOpener(ArsenalOpener(by: hc.id, turn: nil))).ok)
        #expect(target.record.opener == nil)
        #expect(journal.lines.contains { $0.contains("opener ignored") && $0.contains(target.id) })
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let current = try await StreamClient(rig, grant: grant)
        defer { current.close() }
        #expect(try await current.call(target.id, .setOpener(ArsenalOpener(by: hc.id, turn: nil))).ok)
        #expect(target.record.opener?.by == hc.id)
        #expect(try await old.call(target.id, .setOpener(nil)).ok)
        #expect(target.record.opener?.by == hc.id)
    }
}

/// Whether a test's saves fail now (read by the write seam, set by the test).
final class SaveFails: @unchecked Sendable {
    var on = true
}
