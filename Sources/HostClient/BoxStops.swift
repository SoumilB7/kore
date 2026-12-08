import Foundation
import LinkProtocol

/// Arsenal's Stop all, and its switch turned off, reach every box this Mac knows, not only the
/// box chats it has a tab for (T2): each box is sent `arsenal.stopAll`, which turns off Arsenal
/// on all of that box's chats. A box not linked now is owed it, kept across a quit
/// (`arsenalStopOwed`), and sent it once its link comes up. A box that answered is owed nothing.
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
        guard owed.contains(key) else { return }
        send(key, link)
    }

    private var sending: Set<String> = []

    private func send(_ key: String, _ link: BoxStopLink) {
        guard sending.insert(key).inserted else { return }
        let spare = (raisedAway[key] ?? []).sorted()
        Task { @MainActor in
            let done = await link.stopArsenal(spare: spare)
            sending.remove(key)
            // Answered (stopped, or a box that has nothing to stop): no longer owed.
            if done {
                owed.remove(key)
                raisedAway[key] = nil
            }
            HostLog.note(key, "arsenal stop all", done ? "sent" : "owed")
        }
    }
}

/// What a Stop all needs of a box's link.
@MainActor
package protocol BoxStopLink: AnyObject {
    /// The box's device id, when this Mac knows it (its KoreNet record).
    var boxDevice: UUID? { get }
    /// Sends `arsenal.stopAll`, leaving on the chats in `spare`: whether the box answered it.
    func stopArsenal(spare: [String]) async -> Bool
}

extension HostConnection: BoxStopLink {
    package func stopArsenal(spare: [String]) async -> Bool {
        var args = ControlArgs()
        args.spare = spare.isEmpty ? nil : spare
        let result = await command { HostWire.command(id: $0, .control(.arsenalStopAll, args)) }
        // Answered, either way: a box's refusal (an old one) won't change by sending it again. A
        // link lost before it answered (`.unknown`), or a box that stopped them but hasn't saved
        // it yet (`.busy`, M3), owes it still.
        return result.ok || (result.code != .unknown && result.code != .busy)
    }
}
