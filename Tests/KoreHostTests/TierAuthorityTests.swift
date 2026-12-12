import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("kore-host, a tier's authority survives downgrades and failed saves", .serialized, .ownClock)
@MainActor
struct TierAuthorityTests {
    let kit = HostArsenalTests()
    typealias Made = HostArsenalTests.Made

    static func soon() -> Int64 { Int64((Date().timeIntervalSince1970 + 3600) * 1000) }

    func dir(_ rig: HostRig, _ hc: HostChat) -> URL { rig.paths.chats.appendingPathComponent(hc.id) }

    func olderBoxWrites(_ rig: HostRig, _ hc: HostChat, _ change: (inout [String: Any]) -> Void) throws {
        let url = dir(rig, hc).appendingPathComponent("meta.json")
        var object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        change(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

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

        try olderBoxWrites(rig, target) { $0["arsenalRev"] = nil; $0["arsenalByBox"] = nil }
        let back = try #require(HostChat.load(dir(rig, target)))
        #expect(back.record.arsenal == "own" && back.record.arsenalRev == rev && back.record.arsenalByBox == true && back.versioned == true)

        try olderBoxWrites(rig, target) { $0["arsenal"] = "watch"; $0["arsenalRev"] = nil; $0["arsenalByBox"] = nil }
        let changed = try #require(HostChat.load(dir(rig, target)))
        #expect(changed.record.arsenal == "watch" && (changed.record.arsenalRev ?? 0) > rev && changed.record.arsenalByBox == true)
        let again = try #require(HostChat.load(dir(rig, target)))
        #expect(again.record.arsenalRev == changed.record.arsenalRev && again.record.arsenal == "watch")

        try FileManager.default.removeItem(at: dir(rig, target).appendingPathComponent(HostChat.authorityFile))
        try olderBoxWrites(rig, target) { $0["arsenal"] = "drive"; $0["arsenalRev"] = nil; $0["arsenalByBox"] = nil }
        let old = try #require(HostChat.load(dir(rig, target)))
        #expect(old.record.arsenal == "drive" && old.record.arsenalRev == 1 && old.record.arsenalByBox == true)
        #expect(rig.host.tierSaid("device", until: Self.soon(), rev: nil, old) != nil && old.record.arsenal == "drive")
        #expect(rig.host.tierSaid(nil, until: nil, rev: nil, old) == nil && old.record.arsenal == nil)
    }

    @Test func aVersionedChatTakesNoVersionlessRaise() async throws {
        let made = Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        #expect(try await client.call(target.id, .setArsenal("watch")).ok && target.arsenal == "watch")
        #expect(target.versioned == nil && target.record.arsenalByBox == nil)
        #expect(try await client.call(target.id, .setArsenal("own", rev: target.record.arsenalRev)).ok && target.arsenal == "own")
        #expect(target.versioned == true && target.record.arsenalByBox == nil)
        let old = try await client.call(target.id, .setArsenal("drive"))
        #expect(!old.ok && old.code == .conflict && target.arsenal == "own", "\(old)")
        let back = try #require(HostChat.load(dir(rig, target)))
        #expect(back.versioned == true)
        #expect(rig.host.tierSaid("drive", until: nil, rev: nil, back) != nil && back.record.arsenal == "own")
        #expect(rig.host.tierSaid("watch", until: nil, rev: nil, back) == nil && back.record.arsenal == "watch")
    }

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
        #expect(try await client.call(target.id, .setArsenal("watch")).code == .busy)
        rig.host.arsenalSaid("own", hc)
        var stopped: LinkMessage.Result?
        if let now = rig.host.apply(.control(.arsenalStopAll, ControlArgs()), id: "s1", control: .full, reply: { stopped = $0 }) { stopped = now }
        #expect(stopped?.ok == false && stopped?.code == .busy && hc.arsenal == nil && target.arsenal == nil)

        failing.on = false
        target.retryHeld()
        #expect(target.lowerHeld == nil && HostMeta.meta(target, raise: true).arsenalUnavailable == nil)
        #expect(try await client.call(target.id, .setArsenal("own", rev: target.record.arsenalRev)).ok && target.arsenal == "own")
        #expect(try #require(HostChat.load(dir(rig, target))).record.arsenal == "own")

        failing.on = true
        let unsaved = try await client.call(target.id, .setArsenal("drive", rev: target.record.arsenalRev))
        #expect(!unsaved.ok && target.arsenal == "own" && target.lowerHeld != nil, "\(unsaved)")
        failing.on = false
        target.retryHeld()
        let reloaded = try #require(HostChat.load(dir(rig, target)))
        #expect(target.lowerHeld == nil && reloaded.record.arsenal == "own")
    }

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

final class SaveFails: @unchecked Sendable {
    var on = true
}
