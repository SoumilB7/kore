import AgentTools
import Foundation
import KoreCore
import LinkProtocol
import KoreUI

@MainActor
package enum AgentGrants {
    package static let switchKey = "agentControl"
    package static var defaults: UserDefaults = .standard

    package static var enabled: Bool { defaults.bool(forKey: switchKey) }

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
        Arsenal.shared.presence = { reason in await AgentChannel.ownerHere(reason) }
        AgentBoxCalls.install()
        AgentChannel.installServiceCards()
        Arsenal.shared.adopt(allowed: enabled)
        Arsenal.shared.servicesKept = hasServices()
        for chat in AgentReads.chatsByID().values { Arsenal.shared.restore(chat) }
    }

    package private(set) static var tiers: [String: AgentTier] = [:]
    package private(set) static var external: AgentTier = .off

    package static func tier(chat id: String) -> AgentTier {
        let tier = tiers[id] ?? .off
        if tier == .device, Arsenal.shared.deviceOver(chat: id) {
            Task { @MainActor in Arsenal.shared.checkLeases() }
            return .own
        }
        return tier
    }

    package static func set(_ tier: AgentTier, chat id: String) {
        tiers[id] = tier == .off ? nil : tier
        AgentRules.lapse(byChat: id, tier: tier.rawValue, home: rulesHome)
        AgentChannel.sync()
        if tier == .off { AgentChannel.current?.revoked(chat: id) }
    }

    package static func setExternal(_ tier: AgentTier) {
        external = tier
        AgentChannel.sync()
        if tier == .off { AgentChannel.current?.revoked(chat: nil) }
    }

    package static func setEnabled(_ on: Bool) {
        defaults.set(on, forKey: switchKey)
        if !on {
            lapseAll()
            tiers = [:]
            external = .off
        }
        AgentChannel.sync()
    }

    package static func stopAll() {
        lapseAll()
        tiers = [:]
        external = .off
        AgentChannel.current?.close(.stopped)
        UILog.event("agent-stop-all")
        if ownReminders { AgentChannel.sync() }
    }

    static func prune(open ids: Set<String>) {
        for id in tiers.keys where !ids.contains(id) { AgentRules.lapse(byChat: id, tier: nil, home: rulesHome) }
        tiers = tiers.filter { ids.contains($0.key) }
    }

    static var rulesHome: URL { KoreFolders.support }

    static func lapseAll() {
        for id in tiers.keys { AgentRules.lapse(byChat: id, tier: nil, home: rulesHome) }
    }

    package static var wanted: Bool { enabled && (!tiers.isEmpty || external != .off || ownReminders) || hasServices() }

    static var hasServices: @MainActor () -> Bool = { AgentChannel.serviceGrants.count > 0 }

    static func servicesChanged() {
        Arsenal.shared.servicesKept = hasServices()
        AgentChannel.sync()
    }

    package static var ownReminders = false
}
