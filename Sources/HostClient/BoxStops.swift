import Foundation
import LinkProtocol

/// Arsenal's Stop all, and its switch turned off, reach every box this Mac knows, not only the
/// box chats it has a tab for (T2): each box is sent `arsenal.stopAll`, which turns off Arsenal
/// on all of that box's chats. A box not linked now is owed it, kept across a quit
/// (`arsenalStopOwed`), and sent it once its link comes up. A box that answered is owed nothing.
///
/// The switch itself (F9): turned off here, the box's own goes off with the Stop all; turned on
/// here, the box's comes back on (`arsenal.switch`, a box that has one). Each is this Mac's own
/// act, said once and owed until answered (`arsenalSwitchOwed`), never the state remembered, so
/// two Macs never flip a box's switch back and forth. Both ride the priority lane (INV-16).
@MainActor
package final class BoxStops {
    package static let shared = BoxStops()

    package init() {}

    package var defaults: UserDefaults? = .standard
    /// Every box's key (as `HostConnection.named` takes it). Tests set their own.
    package var boxes: @MainActor () -> [String] = {
        DevicesPicture.boxKeys(listed: BoxList.shared.boxes.map(\.alias), entries: Array(NodeDirectory.shared.all.values)).map(\.key)
    }
    /// The box's link while it's up and its state is in; nil otherwise (nothing is dialled). Tests
    /// set their own.
    package var linked: @MainActor (String) -> BoxStopLink? = { key in HostConnection.existing(key).flatMap { $0.isOnline ? $0 : nil } }

    nonisolated static let owedKey = "arsenalStopOwed"
    nonisolated static let switchKey = "arsenalSwitchOwed"

    /// The switch turned on or off here: on names the box switch's version this Mac saw then
    /// (nil: none seen), so another device's later off stands.
    package struct SwitchAct: Equatable, Sendable {
        package var on: Bool
        package var rev: Int?
        package init(on: Bool, rev: Int? = nil) {
            self.on = on
            self.rev = rev
        }
    }

    /// The switch turned on or off here, owed to each box until it answers.
    package var switchOwed: [String: SwitchAct] {
        get {
            let kept = defaults?.dictionary(forKey: Self.switchKey) ?? [:]
            return kept.compactMapValues { value in
                guard let fields = value as? [String: Any], let on = fields["on"] as? Bool else { return nil }
                return SwitchAct(on: on, rev: fields["rev"] as? Int)
            }
        }
        set {
            guard !newValue.isEmpty else { return defaults?.removeObject(forKey: Self.switchKey) ?? () }
            defaults?.set(newValue.mapValues { act -> [String: Any] in act.rev.map { ["on": act.on, "rev": $0] } ?? ["on": act.on] }, forKey: Self.switchKey)
        }
    }

    /// The box switch's version this Mac last saw (its link's, up or not). Tests set their own.
    package var switchRev: @MainActor (String) -> Int? = { key in HostConnection.existing(key)?.arsenalSwitchRev }

    /// The switch turned off or on here: off stops every box's chats and turns its switch off;
    /// on turns it on again. Owed until each box answers.
    package func switched(_ on: Bool) {
        let all = boxes()
        guard !all.isEmpty else { return }
        if !on {
            owed.formUnion(all)
            for key in all { raisedAway[key] = nil }
        }
        var owing = switchOwed
        for key in all { owing[key] = SwitchAct(on: on, rev: on ? switchRev(key) : nil) }
        switchOwed = owing
        HostLog.note("arsenal", "switch \(on ? "on" : "off")", "\(all.count) boxes")
        for key in all { if let link = linked(key) { send(key, link) } }
    }

    /// A forgotten box's owed Stop all, kept by its device id (FC2-1): added again under any key,
    /// it's still owed.
    nonisolated static func deviceKey(_ device: UUID) -> String { "device:" + device.uuidString.lowercased() }

    /// The box chats turned on again here after a Stop all their box is owed, by box: it leaves
    /// them on (T2). Kept as long as the raise itself waits (`LinkChatBackend`'s, not across a
    /// quit); no clock is compared (FC2-2).
    package private(set) var raisedAway: [String: Set<String>] = [:]

    /// A box chat's tier said here while its box is away: on, it's spared by the Stop all owed
    /// there (made after it); off, it isn't.
    package func raised(_ key: String, chat: String, on: Bool) {
        guard owed.contains(key) else { return }
        if on { raisedAway[key, default: []].insert(chat) } else { raisedAway[key]?.remove(chat) }
    }

    /// The boxes owed a Stop all.
    package var owed: Set<String> {
        get { Set(defaults?.stringArray(forKey: Self.owedKey) ?? []) }
        set {
            if newValue.isEmpty { defaults?.removeObject(forKey: Self.owedKey) } else { defaults?.set(newValue.sorted(), forKey: Self.owedKey) }
        }
    }

    /// Stop all: every box owes it until it answers; each linked now is sent it now.
    package func stopAll() {
        let all = boxes()
        guard !all.isEmpty else { return }
        owed.formUnion(all)
        // Turned on before this Stop all: stopped by it too.
        for key in all { raisedAway[key] = nil }
        HostLog.note("arsenal", "stop all", "\(all.count) boxes")
        for key in all { if let link = linked(key) { send(key, link) } }
    }

    /// A box's link came up (its snapshot is in): what it's owed goes now.
    package func linkedUp(_ key: String, _ link: BoxStopLink) {
        // Owed since before it was forgotten here and added again: this key's now.
        if let device = link.boxDevice.map(Self.deviceKey), owed.contains(device) {
            owed = owed.subtracting([device]).union([key])
        }
        if let device = link.boxDevice.map(Self.deviceKey), let on = switchOwed[device] {
            var owing = switchOwed
            owing[device] = nil
            owing[key] = on
            switchOwed = owing
        }
        guard owed.contains(key) || switchOwed[key] != nil else { return }
        send(key, link)
    }

    private var sending: Set<String> = []

    private func send(_ key: String, _ link: BoxStopLink) {
        guard sending.insert(key).inserted else { return }
        let spare = (raisedAway[key] ?? []).sorted()
        let asked = switchOwed[key]
        Task { @MainActor in
            var done = true
            if owed.contains(key) || asked?.on == false {
                done = await link.stopArsenal(spare: spare, switchOff: asked?.on == false)
                // Answered (stopped, or a box that has nothing to stop): no longer owed.
                if done {
                    owed.remove(key)
                    raisedAway[key] = nil
                    if asked?.on == false, switchOwed[key] == asked { switchOwed[key] = nil }
                }
                HostLog.note(key, "arsenal stop all", done ? "sent" : "owed")
            }
            if done, let asked, asked.on {
                done = await link.switchArsenalOn(rev: asked.rev)
                if done, switchOwed[key] == asked { switchOwed[key] = nil }
                HostLog.note(key, "arsenal switch on", done ? "sent" : "owed")
            }
            sending.remove(key)
            // Turned the other way while this went: that goes too.
            if done, switchOwed[key] != nil, switchOwed[key] != asked, let link = linked(key) { send(key, link) }
        }
    }
}

/// What a Stop all needs of a box's link.
@MainActor
package protocol BoxStopLink: AnyObject {
    /// The box's device id, when this Mac knows it (its KoreNet record).
    var boxDevice: UUID? { get }
    /// Sends `arsenal.stopAll`, leaving on the chats in `spare`, and turning the box's switch off
    /// with it (`switchOff`): whether the box answered it.
    func stopArsenal(spare: [String], switchOff: Bool) async -> Bool
    /// Turns the box's switch on (`arsenal.switch`) as it was at `rev` (nil: as it is now): whether
    /// that's done with (answered, or a box with no switch).
    func switchArsenalOn(rev: Int?) async -> Bool
}

extension HostConnection: BoxStopLink {
    package func stopArsenal(spare: [String], switchOff: Bool) async -> Bool {
        var args = ControlArgs()
        args.spare = spare.isEmpty ? nil : spare
        // An older box reads it as a plain Stop all.
        if switchOff { args.on = false }
        let result = await command({ HostWire.command(id: $0, .control(.arsenalStopAll, args)) }, urgent: true)
        // Answered, either way: a box's refusal (an old one) won't change by sending it again. A
        // link lost before it answered (`.unknown`), or a box that stopped them but hasn't saved
        // it yet (`.busy`, M3), owes it still.
        return result.ok || (result.code != .unknown && result.code != .busy)
    }

    package func switchArsenalOn(rev: Int?) async -> Bool {
        // A box with no switch of its own has nothing to turn on.
        guard caps.contains(Self.arsenalSwitchCap) else { return true }
        var args = ControlArgs()
        args.on = true
        args.rev = rev ?? arsenalSwitchRev ?? 0
        let result = await command { HostWire.command(id: $0, .control(.arsenalSwitch, args)) }
        // Refused because it changed there since (another device turned it off after this Mac
        // last looked): that later word stands, and nothing's owed.
        return result.ok || (result.code != .unknown && result.code != .busy)
    }

    /// What a box with its own Arsenal switch says in its welcome (`HostSwitch.cap`).
    package static let arsenalSwitchCap = "arsenal-switch"
}
