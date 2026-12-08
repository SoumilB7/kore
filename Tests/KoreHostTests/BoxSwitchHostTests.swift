import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14, S1's rest on the box: its own Arsenal switch (F9) and the take-over tombstone (FC3-3).
extension TierAuthorityTests {
    /// On again only from a full grant that saw the version it is now; unreadable, it's off.
    @Test func theBoxsSwitchTurnsOnOnlyFromTheOwnerOnTheVersionSeen() async throws {
        let made = HostArsenalTests.Made()
        let (rig, _, target) = try kit.rig(made)
        defer { rig.finish() }
        #expect(rig.host.tierSaid("drive", until: nil, rev: target.record.arsenalRev ?? 0, target) == nil)
        var stopped: LinkMessage.Result?
        var off = ControlArgs()
        off.on = false
        // Any grant may stop all and turn it off (a lower).
        if let now = rig.host.apply(.control(.arsenalStopAll, off), id: "s1", control: .act, reply: { stopped = $0 }) { stopped = now }
        #expect(stopped?.ok == true && target.arsenal == nil && !rig.host.arsenalSwitch.on && rig.host.arsenalSwitch.rev == 1)
        func on(_ rev: Int, _ control: GrantControl) -> LinkMessage.Result? {
            var args = ControlArgs()
            args.on = true
            args.rev = rev
            return rig.host.apply(.control(.arsenalSwitch, args), id: "o", control: control) { _ in }
        }
        #expect(on(1, .act)?.code == .deniedControl && !rig.host.arsenalSwitch.on)
        #expect(on(0, .full)?.code == .conflict && !rig.host.arsenalSwitch.on)
        #expect(on(1, .full)?.ok == true && rig.host.arsenalSwitch == HostSwitch(on: true, rev: 2))
        #expect(HostSwitch.load(rig.paths) == HostSwitch(on: true, rev: 2))
        // A file that doesn't read: off (INV-13).
        try Data("{".utf8).write(to: rig.paths.state.appendingPathComponent(HostSwitch.file))
        #expect(!HostSwitch.load(rig.paths).on)
    }

    /// FC3-3: an opener said before the owner's last take-over (a Mac's memory, a call already
    /// on its way) isn't taken, across a restart; a put-back naming the take-over it undoes is.
    @Test func anOpenerFromBeforeATakeOverIsntTaken() async throws {
        let made = HostArsenalTests.Made()
        let (rig, hc, target) = try kit.rig(made)
        defer { rig.finish() }
        let journal = Journal()
        let grant = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let client = try await StreamClient(rig, grant: grant)
        defer { client.close() }
        let helper = ArsenalOpener(by: hc.id, turn: "t1")
        #expect(try await client.call(target.id, .setOpener(helper)).ok && target.record.opener == helper && target.openerGen == nil)
        // The owner takes it over: the generation moves, and the meta says it.
        #expect(try await client.call(target.id, .setOpener(nil, saw: nil)).ok && target.record.opener == nil)
        #expect(target.openerGen == 1 && HostMeta.meta(target, raise: true).openerGen == 1)
        // Said on the generation before: not taken, journaled.
        let stale = try await client.call(target.id, .setOpener(helper, saw: 0))
        #expect(!stale.ok && stale.code == .conflict && target.record.opener == nil, "\(stale)")
        #expect(journal.lines.contains { $0.contains("opener ignored") && $0.contains("taken over") })
        // Put back on the generation it undoes: taken.
        #expect(try await client.call(target.id, .setOpener(helper, saw: 1)).ok && target.record.opener == helper)
        // Taken over again, then a restart: still refused on the older generation.
        #expect(try await client.call(target.id, .setOpener(nil, saw: 1)).ok && target.openerGen == 2)
        let back = try #require(HostChat.load(dir(rig, target)))
        #expect(back.openerGen == 2 && !back.setOpener(helper, saw: 1) && back.record.opener == nil)
    }
}

extension HostArsenalTests.HostServiceSendTests {
    /// F9: with the box's switch off, a service sends nothing (and it isn't counted as a failed
    /// try); back on, it sends.
    @Test func aServiceSendsNothingWhileTheBoxsSwitchIsOff() async throws {
        let (rig, target, owner, _) = try rig()
        defer { rig.finish() }
        let (_, pass) = try grant(rig, owner, "watcher")
        rig.host.setSwitch(false, by: "test", reason: "test")
        let refused = send(rig, "watcher", pass, target.id)
        #expect(!refused.ok && refused.text == HostDaemon.switchOffLine, "\(refused.text)")
        rig.host.setSwitch(true, by: "test", reason: "test")
        #expect(send(rig, "watcher", pass, target.id).ok)
    }
}
