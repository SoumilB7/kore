import Foundation
import HostClient
import Observation
import src

@MainActor @Observable
package final class Arsenal {
    package static let shared = Arsenal()

    private init() {
        Chat.heldLetIn = { chat, by, messages in UILog.event("arsenal-held-let-in", ["chat": chat, "by": by, "messages": "\(messages)"]) }
        Chat.cardAnswered = { chat, card, what, by in UILog.event("arsenal-card-answered", ["chat": chat, "card": card, "what": what, "by": by]) }
    }

    package private(set) var allowed = false
    package var servicesKept = false
    package private(set) var anyOn = false
    @ObservationIgnored let chats = NSHashTable<Chat>.weakObjects()

    @ObservationIgnored var deviceUntil: [UUID: Date] = [:]
    var deviceEnded: Set<UUID> = []
    @ObservationIgnored var asking: Set<UUID> = []
    @ObservationIgnored package var now: @MainActor () -> Date = Date.init
    @ObservationIgnored package var presence: @MainActor (_ reason: String) async -> Bool = { _ in false }
    @ObservationIgnored package var at: @MainActor (Date, @escaping @MainActor () -> Void) -> Void = { date, work in
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(date.timeIntervalSinceNow, 0)) { MainActor.assumeIsolated { work() } }
    }

    package func adopt(allowed: Bool) { self.allowed = allowed }

    package func setAllowed(_ allowed: Bool, tellBoxes: Bool = true) {
        guard allowed != self.allowed else { return }
        self.allowed = allowed
        if !allowed { clearChats() }
        if tellBoxes { switchBoxes(allowed) }
        AgentTaps.setAllowed?(allowed)
        UILog.event("arsenal-switch", ["on": allowed ? "yes" : "no"])
    }

    package func stopAll() {
        setAllowed(false)
        clearChats()
        stopBoxes()
        AgentTaps.stopAll?()
    }

    @ObservationIgnored var stopBoxes: @MainActor () -> Void = {}

    @ObservationIgnored var switchBoxes: @MainActor (Bool) -> Void = { _ in }

    package func reachBoxes() {
        stopBoxes = { BoxStops.shared.stopAll() }
        switchBoxes = { BoxStops.shared.switched($0) }
    }

    private func clearChats() {
        ArsenalMemory.clear()
        deviceUntil = [:]
        deviceEnded = []
        for chat in chats.allObjects {
            chat.arsenalKept = nil
            chat.arsenal = nil
            chat.compactAfterTurn = false
            Self.told(chat)
        }
        chats.removeAllObjects()
        anyOn = false
    }

    package func flip(_ chat: Chat) {
        if chat.arsenal != nil { return turnOff(chat) }
        guard Self.unavailable(chat) == nil else { return }
        if !allowed {
            setAllowed(true)
            chat.note("Chats can use Arsenal now")
        }
        turnOn(chat)
    }

    static let key = "⌥⌘K"

    package func turnOn(_ chat: Chat) {
        guard allowed, chat.arsenal == nil, Self.unavailable(chat) == nil else { return }
        if needsPresence(chat.arsenalLast, chat) {
            chat.arsenalLast = .own
            deviceEnded.insert(chat.id)
            dropLease(chat)
        } else if chat.arsenalLast == .device, chat.services.onBox, let until = deviceUntil(chat) {
            scheduleLapse(chat, at: until)
        }
        chat.arsenal = chat.arsenalLast
        chats.add(chat)
        anyOn = true
        AgentTaps.setTier?(chat.id.uuidString, chat.arsenalLast)
        Self.told(chat)
        Self.keep(chat)
        UILog.event("arsenal", ["chat": chat.id.uuidString, "tier": chat.arsenalLast.rawValue])
        if chat.arsenalLast.opensChats, !chat.services.onBox { ArsenalModels.fetch("codex", folder: chat.folder) }
    }

    package func choose(_ tier: ArsenalTier, _ chat: Chat) {
        guard tier.built, allowed, Self.unavailable(chat) == nil else { return }
        if needsPresence(tier, chat) { return giveDevice(chat) }
        deviceEnded.remove(chat.id)
        if tier != .device { dropLease(chat) }
        chat.arsenalLast = tier
        guard chat.arsenal != nil else { return turnOn(chat) }
        guard chat.arsenal != tier else { return }
        if tier == .watch { chat.compactAfterTurn = false }
        chat.arsenal = tier
        AgentTaps.setTier?(chat.id.uuidString, tier)
        Self.told(chat)
        Self.keep(chat)
        UILog.event("arsenal", ["chat": chat.id.uuidString, "tier": tier.rawValue])
        if tier.opensChats, !chat.services.onBox { ArsenalModels.fetch("codex", folder: chat.folder) }
    }

    package func linkSet(_ tier: ArsenalTier?, _ chat: Chat, fromBox: Bool = false) -> Bool {
        guard let tier else {
            turnOff(chat)
            return true
        }
        guard tier.built, Self.unavailable(chat) == nil else { return false }
        if needsPresence(tier, chat) {
            Self.told(chat)
            return false
        }
        if !allowed {
            setAllowed(true, tellBoxes: !fromBox)
            chat.note("Chats can use Arsenal now")
        }
        choose(tier, chat)
        return chat.arsenal == tier
    }

    package func turnOff(_ chat: Chat) {
        deviceEnded.remove(chat.id)
        dropLease(chat)
        guard chat.arsenal != nil else { return }
        chat.arsenal = nil
        chat.compactAfterTurn = false
        chats.remove(chat)
        anyOn = chats.anyObject != nil
        AgentTaps.setTier?(chat.id.uuidString, nil)
        Self.told(chat)
        Self.keep(chat)
        UILog.event("arsenal", ["chat": chat.id.uuidString, "tier": "off"])
    }

    package func restore(_ chat: Chat, kept: Bool = false) {
        chat.arsenalWaiting = false
        if chat.services.onBox, !kept { return }
        guard !chat.arsenalByAgent, chat.arsenal == nil, let tier = ArsenalMemory.tier(chat), tier.built, allowed else { return }
        chat.arsenalKept = ArsenalMemory.key(chat)
        guard Self.unavailable(chat) == nil else {
            chat.arsenalWaiting = true
            return
        }
        chat.arsenalLast = tier
        turnOn(chat)
    }

    package func identified(_ chat: Chat) {
        if chat.arsenal != nil { Self.keep(chat) } else { restore(chat) }
    }

    static func keep(_ chat: Chat) { ArsenalMemory.save(chat) }

    func closed(_ chat: Chat) {
        chats.remove(chat)
        anyOn = chats.anyObject != nil
    }

    static func told(_ chat: Chat) { (chat.services as? BoxChatServices)?.arsenalChanged(chat) }

    // Codex's default sandbox blocks the Unix socket; only Full access, or the unsandboxed MCP server, reaches Kore.
    package static func unavailable(_ chat: Chat) -> String? {
        if chat.services.onBox { return nil }
        return chat.provider == .codex && chat.controls.mode != CodexModes.fullAccess
            ? "Codex's sandbox blocks this. It works in Full access." : nil
    }

    func row(_ chat: Chat) -> OptionItem {
        if let tier = chat.arsenal {
            let ended = deviceEnded.contains(chat.id) ? " · Device ended" : ""
            return OptionItem("Arsenal · \(tier.title)" + ended, tint: Theme.Arsenal.color(tier), key: Self.key) { [self] in flip(chat) }
        }
        if Self.unavailable(chat) != nil { return OptionItem("Arsenal · Codex needs Full access", enabled: false, key: Self.key) }
        return OptionItem("Arsenal", key: Self.key) { [self] in flip(chat) }
    }

    func tierItems(_ chat: Chat) -> [OptionItem] {
        var items: [OptionItem] = []
        if deviceEnded.contains(chat.id) {
            items += [OptionItem(Self.deviceEndedLine, tint: Theme.Arsenal.color(.device)) { [self] in choose(.device, chat) }, .rule]
        }
        items += [OptionItem("Off", checked: chat.arsenal == nil) { [self] in turnOff(chat) }]
        items += ArsenalTier.allCases.filter(\.built).map { tier in
            OptionItem(tier.title, checked: chat.arsenal == tier, tint: chat.arsenal == tier ? Theme.Arsenal.color(tier) : nil) { [self] in
                choose(tier, chat)
            }
        }
        items += ArsenalAgentRules.items(chat)
        if !chat.services.onBox { items += ArsenalServices.items() }
        items += [.rule, OptionItem("Stop agent control", destructive: true) { [self] in stopAll() }]
        return items
    }
}
