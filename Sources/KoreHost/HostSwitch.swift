import Foundation
import KoreCore
import LinkProtocol
import src

struct HostSwitch: Codable, Equatable {
    var on = true
    var rev = 0

    static let file = "arsenal.json"
    static let cap = "arsenal-switch"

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
    static var switchOffLine: String {
        "Arsenal is off on \(boxName): services send only while it's on. Turn it on in Kore."
    }

    func snapshotExtras(clis: [CLIState]?) -> LinkExtras {
        var extras = switchExtras
        extras.clis = clis
        extras.ghSignedIn = ghSignedIn
        return extras
    }

    var switchExtras: LinkExtras {
        LinkExtras(arsenalOff: arsenalSwitch.on ? nil : true, arsenalSwitchRev: arsenalSwitch.rev, stateNote: layoutStore.note, layout: layoutState)
    }

    @discardableResult
    func setSwitch(_ on: Bool, by: String?, reason: String) -> Bool {
        guard on != arsenalSwitch.on else { return true }
        arsenalSwitch = HostSwitch(on: on, rev: arsenalSwitch.rev + 1)
        let saved = saveSwitch()
        if !saved, on {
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
    func tierNote(_ chat: Chat) -> String? {
        guard let hc = chats.first(where: { $0.chat === chat }) else { return nil }
        let now = hc.arsenalEnded ? "own" : hc.arsenal
        let told = hc.arsenalTold ?? nil
        guard now != told, hc.arsenalTold != nil || now != nil else { return nil }
        hc.arsenalTold = .some(now)
        return KoreReach.note(tier: now.flatMap(ArsenalTier.init(rawValue:))?.title, chat: AgentRefs.short(hc.id))
    }
}
