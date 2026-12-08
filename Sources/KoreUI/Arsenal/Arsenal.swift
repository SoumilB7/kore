import Foundation
import HostClient
import Observation
import src

/// Arsenal: one chat's agent may use Kore itself through `kore` (`z-docs/design/arsenal-button.html`).
/// This is what the tab's right-click, ⌥⌘K, the titlebar's icon and the Account popup act on; `AgentGrants`
/// (KoreLink, through `AgentTaps`) opens the socket to match. Each chat's tier is kept across closing
/// it and Kore's restarts (`ArsenalMemory`) until the user turns it off.
@MainActor @Observable
package final class Arsenal {
    package static let shared = Arsenal()

    private init() {
        Chat.heldLetIn = { chat, by, messages in UILog.event("arsenal-held-let-in", ["chat": chat, "by": by, "messages": "\(messages)"]) }
        Chat.cardAnswered = { chat, card, what, by in UILog.event("arsenal-card-answered", ["chat": chat, "card": card, "what": what, "by": by]) }
    }

    /// The switch "Let chats use Arsenal". Off: no chat can have it and no button shows.
    package private(set) var allowed = false
    /// Some chat has it on.
    package private(set) var anyOn = false
    @ObservationIgnored let chats = NSHashTable<Chat>.weakObjects()

    /// Box chats' Device, given here with Touch ID, until when, by chat id (`ArsenalDeviceLease`).
    @ObservationIgnored var deviceUntil: [UUID: Date] = [:]
    /// Box chats whose Device ended (ran out, or wasn't given back): their tab and popup say so.
    package internal(set) var deviceEnded: Set<UUID> = []
    /// Box chats whose Device the owner is being asked for now.
    @ObservationIgnored var asking: Set<UUID> = []
    /// The clock leases run on (tests move their own).
    @ObservationIgnored package var now: @MainActor () -> Date = Date.init
    /// The owner here, at this Mac: Touch ID or the Mac's password, `reason` in the prompt.
    /// KoreLink puts the approval key's (`AgentGrants.install`); unset, nobody is.
    @ObservationIgnored package var presence: @MainActor (_ reason: String) async -> Bool = { _ in false }
    /// Runs `work` at `date` by the wall clock (a Mac asleep past it runs it on waking); tests hold it.
    @ObservationIgnored package var at: @MainActor (Date, @escaping @MainActor () -> Void) -> Void = { date, work in
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(date.timeIntervalSinceNow, 0)) { MainActor.assumeIsolated { work() } }
    }

    /// The switch as saved, at launch: no chat has it yet, so nothing opens.
    package func adopt(allowed: Bool) { self.allowed = allowed }

    /// `tellBoxes`: the owner's own act, which every box's switch follows (F9); not a tier this
    /// Mac took from a box's state, which says nothing back.
    package func setAllowed(_ allowed: Bool, tellBoxes: Bool = true) {
        guard allowed != self.allowed else { return }
        self.allowed = allowed
        if !allowed { clearChats() }
        if tellBoxes { switchBoxes(allowed) }
        AgentTaps.setAllowed?(allowed)
        UILog.event("arsenal-switch", ["on": allowed ? "yes" : "no"])
    }

    /// "Stop agent control": every chat off and the socket closed; the switch stays as it is.
    package func stopAll() {
        clearChats()
        stopBoxes()
        AgentTaps.stopAll?()
    }

    /// Every box's chats too, those with no tab here included (T2): each box turns them off itself,
    /// now if linked, else once it links (`BoxStops`). Nothing until Kore's launch says so
    /// (`reachBoxes`): a test or a storyline never reaches the owner's boxes.
    @ObservationIgnored package var stopBoxes: @MainActor () -> Void = {}

    /// The switch turned off or on here, to every box (`BoxStops.switched`); the same reach as
    /// `stopBoxes`.
    @ObservationIgnored package var switchBoxes: @MainActor (Bool) -> Void = { _ in }

    /// Kore's own launch: Stop all and the switch reach every box.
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

    /// The tab's right-click and ⌥⌘K. With the switch off, the first use turns it on, and the chat
    /// says so in one line.
    package func flip(_ chat: Chat) {
        if chat.arsenal != nil { return turnOff(chat) }
        guard Self.unavailable(chat) == nil else { return }
        if !allowed {
            setAllowed(true)
            chat.note("Chats can use Arsenal now")
        }
        turnOn(chat)
    }

    /// The toggle's key, shown wherever the toggle is.
    static let key = "⌥⌘K"

    /// At the chat's last tier, or Watch the first time.
    package func turnOn(_ chat: Chat) {
        guard allowed, chat.arsenal == nil, Self.unavailable(chat) == nil else { return }
        // A box's chat comes back at Device only while what Touch ID gave runs; else at Window,
        // saying so.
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

    /// A tier from its popup: on at it, or moved to it while on. It's the chat's last tier from then.
    package func choose(_ tier: ArsenalTier, _ chat: Chat) {
        guard tier.built, allowed, Self.unavailable(chat) == nil else { return }
        // A box's chat at Device: the owner at this Mac first (Touch ID), for 24 hours.
        if needsPresence(tier, chat) { return giveDevice(chat) }
        deviceEnded.remove(chat.id)
        if tier != .device { dropLease(chat) }
        chat.arsenalLast = tier
        guard chat.arsenal != nil else { return turnOn(chat) }
        guard chat.arsenal != tier else { return }
        // A compaction Own asked for goes with Own.
        if tier == .watch { chat.compactAfterTurn = false }
        chat.arsenal = tier
        AgentTaps.setTier?(chat.id.uuidString, tier)
        Self.told(chat)
        Self.keep(chat)
        UILog.event("arsenal", ["chat": chat.id.uuidString, "tier": tier.rawValue])
        // Window and up open chats on a model the CLI lists: Codex's, when no chat of it has said them yet.
        if tier.opensChats, !chat.services.onBox { ArsenalModels.fetch("codex", folder: chat.folder) }
    }

    /// A tier from the link, with full control (`z-docs/link-protocol.md`, 1.3): the tiers popup's
    /// path, nil being its Off. The first use turns the switch on and the chat says so, as the
    /// right-click does. False: a tier not built, or a chat that can't have it now.
    /// `fromBox`: the tier a box's state says its chat has, taken here; it turns this Mac's
    /// switch on without telling the boxes (only the owner's own act does, F9).
    package func linkSet(_ tier: ArsenalTier?, _ chat: Chat, fromBox: Bool = false) -> Bool {
        guard let tier else {
            turnOff(chat)
            return true
        }
        guard tier.built, Self.unavailable(chat) == nil else { return false }
        // A box's chat's Device is given only here, with Touch ID: never by the link (a phone, or
        // the box's other clients). The box hears the tier it has.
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
        // A compaction it asked for doesn't outlive its access.
        chat.compactAfterTurn = false
        chats.remove(chat)
        anyOn = chats.anyObject != nil
        AgentTaps.setTier?(chat.id.uuidString, nil)
        Self.told(chat)
        Self.keep(chat)
        UILog.event("arsenal", ["chat": chat.id.uuidString, "tier": "off"])
    }

    /// A chat back in a window (its tab reopened, Kore restarted): on at the tier it had, when the
    /// switch is on and it can have it now. A Codex chat whose mode isn't Full access yet waits for it.
    /// A box's chat takes its tier from the box's state only (S1's rest): its memory here is a
    /// cache, read only for an older box that keeps no version (`kept`, on its first state).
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

    /// The CLI named the chat's session: a tier on now is kept under it, or one kept is brought back.
    package func identified(_ chat: Chat) {
        if chat.arsenal != nil { Self.keep(chat) } else { restore(chat) }
    }

    /// Kept for the next time the chat comes back (a box's chat by its box and id there).
    static func keep(_ chat: Chat) { ArsenalMemory.save(chat) }

    func closed(_ chat: Chat) {
        chats.remove(chat)
        anyOn = chats.anyObject != nil
    }

    /// A box's chat: the box shows its new tier to its other clients (1.9).
    static func told(_ chat: Chat) { (chat.services as? BoxChatServices)?.arsenalChanged(chat) }

    /// Why this chat can't have it now. Codex's default sandbox refuses the socket, and Kore doesn't
    /// open a hole in it: only Full access reaches Kore. A chat on a box reaches Kore through its
    /// box's MCP server alone, which Codex runs outside its sandbox.
    package static func unavailable(_ chat: Chat) -> String? {
        if chat.services.onBox { return nil }
        return chat.provider == .codex && chat.controls.mode != CodexModes.fullAccess
            ? "Codex's sandbox blocks this. It works in Full access." : nil
    }

    /// Its row in the tab's right-click popup: the tier while on, dim with why when it can't be.
    func row(_ chat: Chat) -> OptionItem {
        if let tier = chat.arsenal {
            let ended = deviceEnded.contains(chat.id) ? " · Device ended" : ""
            return OptionItem("Arsenal · \(tier.title)" + ended, tint: Theme.Arsenal.color(tier), key: Self.key) { [self] in flip(chat) }
        }
        if Self.unavailable(chat) != nil { return OptionItem("Arsenal · Codex needs Full access", enabled: false, key: Self.key) }
        return OptionItem("Arsenal", key: Self.key) { [self] in flip(chat) }
    }

    /// The tiers' popup: the tier names and the way out, nothing else.
    func tierItems(_ chat: Chat) -> [OptionItem] {
        var items: [OptionItem] = []
        // Its Device ran out: one quiet row to give it again (Touch ID).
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
        items += ArsenalServices.items()
        items += [.rule, OptionItem("Stop agent control", destructive: true) { [self] in stopAll() }]
        return items
    }
}
