import Foundation
import LinkProtocol

@MainActor
package final class BoxStops {
    package static let shared = BoxStops()

    package init() {}

    package var defaults: UserDefaults? = .standard
    package var boxes: @MainActor () -> [String] = {
        DevicesPicture.boxKeys(listed: BoxList.shared.boxes.map(\.alias), entries: Array(NodeDirectory.shared.all.values)).map(\.key)
    }
    package var linked: @MainActor (String) -> BoxStopLink? = { key in HostConnection.existing(key).flatMap { $0.isOnline ? $0 : nil } }

    nonisolated static let owedKey = "arsenalStopOwed"
    nonisolated static let switchKey = "arsenalSwitchOwed"

    package struct SwitchAct: Equatable, Sendable {
        package var on: Bool
        package var rev: Int?
        package init(on: Bool, rev: Int? = nil) {
            self.on = on
            self.rev = rev
        }
    }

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

    package var switchRev: @MainActor (String) -> Int? = { key in HostConnection.existing(key)?.arsenalSwitchRev }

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

    nonisolated static func deviceKey(_ device: UUID) -> String { "device:" + device.uuidString.lowercased() }

    private(set) var raisedAway: [String: Set<String>] = [:]

    package func raised(_ key: String, chat: String, on: Bool) {
        guard owed.contains(key) else { return }
        if on { raisedAway[key, default: []].insert(chat) } else { raisedAway[key]?.remove(chat) }
    }

    package var owed: Set<String> {
        get { Set(defaults?.stringArray(forKey: Self.owedKey) ?? []) }
        set {
            if newValue.isEmpty { defaults?.removeObject(forKey: Self.owedKey) } else { defaults?.set(newValue.sorted(), forKey: Self.owedKey) }
        }
    }

    package func stopAll() {
        let all = boxes()
        guard !all.isEmpty else { return }
        owed.formUnion(all)
        for key in all { raisedAway[key] = nil }
        HostLog.note("arsenal", "stop all", "\(all.count) boxes")
        for key in all { if let link = linked(key) { send(key, link) } }
    }

    package func linkedUp(_ key: String, _ link: BoxStopLink) {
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
            if done, switchOwed[key] != nil, switchOwed[key] != asked, let link = linked(key) { send(key, link) }
        }
    }
}

@MainActor
package protocol BoxStopLink: AnyObject {
    var boxDevice: UUID? { get }
    func stopArsenal(spare: [String], switchOff: Bool) async -> Bool
    func switchArsenalOn(rev: Int?) async -> Bool
}

extension HostConnection: BoxStopLink {
    package func stopArsenal(spare: [String], switchOff: Bool) async -> Bool {
        var args = ControlArgs()
        args.spare = spare.isEmpty ? nil : spare
        if switchOff { args.on = false }
        let result = await command({ HostWire.command(id: $0, .control(.arsenalStopAll, args)) }, urgent: true)
        return result.ok || (result.code != .unknown && result.code != .busy)
    }

    package func switchArsenalOn(rev: Int?) async -> Bool {
        guard caps.contains(Self.arsenalSwitchCap) else { return true }
        var args = ControlArgs()
        args.on = true
        args.rev = rev ?? arsenalSwitchRev ?? 0
        let result = await command { HostWire.command(id: $0, .control(.arsenalSwitch, args)) }
        return result.ok || (result.code != .unknown && result.code != .busy)
    }

    package static let arsenalSwitchCap = "arsenal-switch"
}
