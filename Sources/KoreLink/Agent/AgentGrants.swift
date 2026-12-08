import AgentTools
import Foundation
import KoreCore
import LinkProtocol
import KoreUI

/// Who may use the agent channel: the master switch (a setting, with no control yet) and each
/// chat's tier, held in memory for this run only. Only Kore changes them (its own UI, later, and
/// tests); nothing on the channel can. Every change opens or closes the socket to match.
@MainActor
package enum AgentGrants {
    /// The master switch's key: off unless the owner turned it on.
    package static let switchKey = "agentControl"
    package static var defaults: UserDefaults = .standard

    package static var enabled: Bool { defaults.bool(forKey: switchKey) }

    /// Connects Arsenal to this, at launch, before any chat registers: the switch as saved, so each
    /// chat's kept tier comes back as it registers. Watch, Own, Drive and Device have commands; a tier not built yet is
    /// Off here, and external callers stay Off.
    package static func install() {
        AgentTaps.setAllowed = { setEnabled($0) }
        AgentTaps.setTier = { chat, tier in
            let granted: AgentTier = switch tier {
            case .watch: .watch
            case .own: .own
            case .drive: .drive
            case .device: .device
            case .full, nil: .off
            }
            set(granted, chat: chat)
        }
        AgentTaps.stopAll = { stopAll() }
        // A box chat's Device: the owner at this Mac, by the approval key's Touch ID.
        Arsenal.shared.presence = { reason in await AgentChannel.ownerHere(reason) }
        AgentBoxCalls.install()
        AgentChannel.installServiceCards()
        Arsenal.shared.adopt(allowed: enabled)
        // Chats open before the switch was read (none at launch) get their kept tiers now.
        for chat in AgentReads.chatsByID().values { Arsenal.shared.restore(chat) }
    }

    /// Each chat's tier, by chat id; a chat not here is Off.
    package private(set) static var tiers: [String: AgentTier] = [:]
    /// What an external caller (a terminal, any tool outside Kore's chats) gets: Off in step 1,
    /// whose card comes later. Tests and storylines set it.
    package private(set) static var external: AgentTier = .off

    package static func tier(chat id: String) -> AgentTier {
        let tier = tiers[id] ?? .off
        // A box chat's Device past its 24 hours is Window from that moment, whatever the timer
        // (`Arsenal.checkLeases`) hasn't done yet.
        if tier == .device, Arsenal.shared.deviceOver(chat: id) {
            Task { @MainActor in Arsenal.shared.checkLeases() }
            return .own
        }
        return tier
    }

    package static func set(_ tier: AgentTier, chat id: String) {
        tiers[id] = tier == .off ? nil : tier
        // Its agent's Always rules kept at a higher tier lapse (`AgentRules`).
        AgentRules.lapse(byChat: id, tier: tier.rawValue, home: rulesHome)
        AgentChannel.sync()
        if tier == .off { AgentChannel.current?.revoked(chat: id) }
    }

    package static func setExternal(_ tier: AgentTier) {
        external = tier
        AgentChannel.sync()
        if tier == .off { AgentChannel.current?.revoked(chat: nil) }
    }

    /// The master switch, from Kore only.
    package static func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: switchKey)
        if !on {
            lapseAll()
            tiers = [:]
            external = .off
        }
        AgentChannel.sync()
    }

    /// "Stop agent control": every grant revoked and the socket closed, at once.
    package static func stopAll() {
        lapseAll()
        tiers = [:]
        external = .off
        AgentChannel.current?.close(.stopped)
        UILog.event("agent-stop-all")
        // Every caller cut off; a chat's own reminder still reaches Kore afresh.
        if ownReminders { AgentChannel.sync() }
    }

    /// Grants of chats no window holds any more are dropped.
    static func prune(open ids: Set<String>) {
        for id in tiers.keys where !ids.contains(id) { AgentRules.lapse(byChat: id, tier: nil, home: rulesHome) }
        tiers = tiers.filter { ids.contains($0.key) }
    }

    /// Where this Mac keeps its agents' rule records (`AgentRules`).
    static var rulesHome: URL { KoreFolders.support }

    /// Every chat with a tier now has none: the rules their agents kept lapse.
    static func lapseAll() {
        for id in tiers.keys { AgentRules.lapse(byChat: id, tier: nil, home: rulesHome) }
    }

    /// Some grant is live, and the switch is on: the socket should exist. Or this Mac has a
    /// service: the socket stays to tell it, clearly, that Arsenal is off (`serviceOffLine`).
    package static var wanted: Bool { enabled && (!tiers.isEmpty || external != .off || ownReminders) || hasServices() }

    /// Whether any service's file is there (read when the socket's state is decided).
    package static var hasServices: @MainActor () -> Bool = { AgentChannel.serviceGrants.count > 0 }

    /// A service made, replaced or revoked: the socket opens or closes for it.
    package static func servicesChanged() { AgentChannel.sync() }

    /// A chat sets its own reminder at Off (`AgentCommand.atOff`), so the socket stays while the
    /// switch is on, every chat Off or not: Kore sets it at launch (`main.swift`). Off in tests and
    /// storylines unless one asks.
    package static var ownReminders = false
}
