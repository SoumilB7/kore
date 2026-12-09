import Foundation
import KoreCore
import LinkProtocol
import src

/// The box's own "Let chats use Arsenal" (S1's rest, F9), kept in `arsenal.json` beside `chats/`,
/// which an older kore-host never touches. Absent, it's on (as before there was one).
///
/// One writer, the box; clients say only their owner's own act, once (a Mac's switch turned off
/// or on, `BoxStops`), never the state they remember, so two Macs can't flip it back and forth.
/// Off rides `arsenal.stopAll` (`on` false): every chat stops, and an older box takes it as a plain
/// Stop all. On is `arsenal.switch`, named by the version the client saw, or comes with an owner's
/// raise that names its tier's version (as a Mac's first raise turns its own switch on). While
/// off, a raise naming no version is refused, and services send nothing.
struct HostSwitch: Codable, Equatable {
    var on = true
    var rev = 0

    static let file = "arsenal.json"
    /// The cap a box with a switch says in its welcome.
    static let cap = "arsenal-switch"

    /// As saved; a file that doesn't read loads as off (INV-13: corrupt authority is minimum).
    static func load(_ paths: HostPaths) -> HostSwitch {
        let url = paths.state.appendingPathComponent(file)
        guard let data = try? Data(contentsOf: url) else { return HostSwitch() }
        guard let kept = try? JSONDecoder().decode(HostSwitch.self, from: data) else {
            HostJournal.note("arsenal switch unreadable", ["file": file])
            return HostSwitch(on: false, rev: 1)
        }
        return kept
    }
}

extension HostDaemon {
    /// Why services send nothing while the switch is off.
    static var switchOffLine: String {
        "Arsenal is off on \(boxName): services send only while it's on. Turn it on in Kore."
    }

    /// A snapshot's extras: the CLIs, `gh`, and the switch.
    func snapshotExtras(clis: [CLIState]?) -> LinkExtras {
        var extras = switchExtras
        extras.clis = clis
        extras.ghSignedIn = ghSignedIn
        return extras
    }

    /// What `snapshot` and `delta` say of it.
    var switchExtras: LinkExtras {
        LinkExtras(arsenalOff: arsenalSwitch.on ? nil : true, arsenalSwitchRev: arsenalSwitch.rev, stateNote: layoutStore.note, layout: layoutState)
    }

    /// Turned off or on by `by` (a device, a grant, a raise): kept on a newer version, journaled
    /// and shown to every client. Whether it's saved; off holds here either way (a lower), and
    /// is saved again with the next change.
    @discardableResult
    func setSwitch(_ on: Bool, by: String?, reason: String) -> Bool {
        guard on != arsenalSwitch.on else { return true }
        arsenalSwitch = HostSwitch(on: on, rev: arsenalSwitch.rev + 1)
        let saved = saveSwitch()
        if !saved, on {
            // An on not kept doesn't stay.
            arsenalSwitch = HostSwitch(on: false, rev: arsenalSwitch.rev + 1)
        }
        HostJournal.note("arsenal switch", ["on": on ? "1" : "0", "by": by, "reason": reason, "rev": "\(arsenalSwitch.rev)", "saved": saved ? nil : "0"])
        let rev = revs.note(extras: true)
        for connection in provenClients where connection.takesPushes() {
            connection.send(.delta(rev: connection.sent(rev), windows: nil, chats: nil, removed: nil, extras: switchExtras))
        }
        return saved
    }

    @discardableResult
    func saveSwitch() -> Bool {
        guard let data = try? JSONEncoder().encode(arsenalSwitch) else { return false }
        do {
            try HostChat.write(data, paths.state.appendingPathComponent(HostSwitch.file))
            return true
        } catch {
            return false
        }
    }

    /// `arsenal.switch` from a client: on, from a full grant that saw the version it is now.
    func switchSaid(_ args: ControlArgs, id: String, control: GrantControl, by: String?) -> LinkMessage.Result {
        func fail(_ code: ResultCode, _ message: String) -> LinkMessage.Result { .init(id: id, ok: false, code: code, message: message) }
        guard control == .full else { return fail(.deniedControl, "Only a Mac with full control turns Arsenal on.") }
        guard args.on == true else { return fail(.invalid, "Turning it off is arsenal.stopAll with on false.") }
        if arsenalSwitch.on { return .init(id: id, ok: true) }
        guard args.rev == arsenalSwitch.rev else { return fail(.conflict, "Arsenal's switch changed on \(Self.boxName) since: look again.") }
        guard setSwitch(true, by: by, reason: "switch") else { return fail(.busy, "Kore couldn't save that on \(Self.boxName).") }
        return .init(id: id, ok: true)
    }
}

extension HostDaemon {
    /// The line a box chat's next message carries when its tier changed since its agent was last
    /// told (S2, F25): the box writes it, whoever sends (a Mac, a phone, a service, another box
    /// chat), and a client's own note isn't taken. None before a tier was ever on.
    func tierNote(_ chat: Chat) -> String? {
        guard let hc = chats.first(where: { $0.chat === chat }) else { return nil }
        let now = hc.arsenalEnded ? "own" : hc.arsenal
        let told = hc.arsenalTold ?? nil
        guard now != told, hc.arsenalTold != nil || now != nil else { return nil }
        hc.arsenalTold = .some(now)
        return KoreReach.note(tier: now.flatMap(ArsenalTier.init(rawValue:))?.title, chat: AgentRefs.short(hc.id))
    }
}
