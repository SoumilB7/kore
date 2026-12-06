import Foundation
import src

/// A box chat's Device (the owner, 2026-12-07, on Edge Cases' FG2-1): at Device a box's chat acts
/// on every chat Kore holds, the Mac's included, so it's given only here, at this Mac, with Touch ID
/// (or the Mac's password), and for 24 hours; then it's back at Window, its tab and Arsenal's popup
/// saying "Device ended · give again". Never through the link (a phone, the box's other clients),
/// never carried by a move. A Mac chat's Device is as it was.
extension Arsenal {
    /// How long Touch ID's Device lasts for a box's chat.
    package static let deviceLease: TimeInterval = 24 * 60 * 60
    package static let deviceEndedLine = "Device ended · give again"
    /// A link's ask for it (a phone, the box's other clients).
    package static let deviceHereLine = "A box chat's Device is given on the Mac, with Touch ID."

    /// `tier` for `chat` needs the owner at this Mac first: a box's chat at Device with no lease
    /// running.
    package func needsPresence(_ tier: ArsenalTier, _ chat: Chat) -> Bool {
        tier == .device && chat.services.onBox && !hasLease(chat)
    }

    package func hasLease(_ chat: Chat) -> Bool { deviceUntil(chat).map { now() < $0 } ?? false }

    /// When its Device ends: this run's, or the one kept across a restart.
    func deviceUntil(_ chat: Chat) -> Date? {
        if let until = deviceUntil[chat.id] { return until }
        guard let key = ArsenalMemory.key(chat), let until = ArsenalMemory.deviceUntil(key: key) else { return nil }
        deviceUntil[chat.id] = until
        return until
    }

    /// A box chat at Device: when it ends (ms since 1970), said to its box with the tier.
    package func deviceEnds(_ chat: Chat) -> Int64? {
        guard chat.arsenal == .device, chat.services.onBox, let until = deviceUntil(chat) else { return nil }
        return Int64((until.timeIntervalSince1970 * 1000).rounded(.down))
    }

    /// The channel's look, by chat id, on every call: a box chat's Device past its time is over
    /// even before the timer has turned it back (a Mac asleep through it).
    package func deviceOver(chat id: String) -> Bool {
        guard let id = UUID(uuidString: id), let until = deviceUntil[id] else { return false }
        return now() >= until
    }

    /// Asks the owner at this Mac, then gives `chat` Device for `deviceLease`. Not given: one line
    /// in the chat says so, and its tier stays.
    func giveDevice(_ chat: Chat) {
        guard asking.insert(chat.id).inserted else { return }
        let reason = "give \u{201C}\(chat.title)\u{201D}, a chat on a box, Arsenal's Device tier for 24 hours"
        Task { @MainActor [weak self, weak chat] in
            guard let self else { return }
            let given = await presence(reason)
            guard let chat else { return }
            asking.remove(chat.id)
            UILog.event("arsenal-device", ["chat": chat.id.uuidString, "given": given ? "yes" : "no"])
            guard given else { return chat.note("Arsenal Device wasn't given: Touch ID didn't confirm it") }
            let until = now().addingTimeInterval(Self.deviceLease)
            deviceUntil[chat.id] = until
            if let key = ArsenalMemory.key(chat) { ArsenalMemory.keepDevice(until, under: key) }
            scheduleLapse(chat, at: until)
            choose(.device, chat)
        }
    }

    func dropLease(_ chat: Chat) {
        guard deviceUntil.removeValue(forKey: chat.id) != nil || ArsenalMemory.key(chat).flatMap(ArsenalMemory.deviceUntil(key:)) != nil else { return }
        if let key = ArsenalMemory.key(chat) { ArsenalMemory.keepDevice(nil, under: key) }
    }

    func scheduleLapse(_ chat: Chat, at until: Date) {
        at(until) { [weak self] in self?.checkLeases() }
    }

    /// Box chats at Device past their time go back to Window, their tab and popup saying so.
    package func checkLeases() {
        for chat in chats.allObjects where chat.arsenal == .device && chat.services.onBox && !hasLease(chat) {
            dropLease(chat)
            deviceEnded.insert(chat.id)
            chat.arsenalLast = .own
            chat.arsenal = .own
            AgentTaps.setTier?(chat.id.uuidString, .own)
            Self.told(chat)
            Self.keep(chat)
            UILog.event("arsenal", ["chat": chat.id.uuidString, "tier": ArsenalTier.own.rawValue, "why": "device-ended"])
        }
    }

    /// A tier carried to a box's chat (a move, a fork): Device comes as Window unless Touch ID's
    /// runs, saying so (`deviceEnded`, once it's on).
    package func carried(_ tier: ArsenalTier, to chat: Chat) -> ArsenalTier { needsPresence(tier, chat) ? .own : tier }

    /// Its Device didn't come with it: the tab and popup say so.
    func deviceNotCarried(_ chat: Chat) { deviceEnded.insert(chat.id) }
}
