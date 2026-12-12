import Foundation
import src

extension Arsenal {
    static let deviceLease: TimeInterval = 24 * 60 * 60
    static let deviceEndedLine = "Device ended · give again"
    package static let deviceHereLine = "A box chat's Device is given on the Mac, with Touch ID."

    package func needsPresence(_ tier: ArsenalTier, _ chat: Chat) -> Bool {
        tier == .device && chat.services.onBox && !hasLease(chat)
    }

    func hasLease(_ chat: Chat) -> Bool { deviceUntil(chat).map { now() < $0 } ?? false }

    func deviceUntil(_ chat: Chat) -> Date? {
        if let until = deviceUntil[chat.id] { return until }
        guard let key = ArsenalMemory.key(chat), let until = ArsenalMemory.deviceUntil(key: key) else { return nil }
        deviceUntil[chat.id] = until
        return until
    }

    func deviceEnds(_ chat: Chat) -> Int64? {
        guard chat.arsenal == .device, chat.services.onBox, let until = deviceUntil(chat) else { return nil }
        return Int64((until.timeIntervalSince1970 * 1000).rounded(.down))
    }

    package func deviceOver(chat id: String) -> Bool {
        guard let id = UUID(uuidString: id), let until = deviceUntil[id] else { return false }
        return now() >= until
    }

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

    package func carried(_ tier: ArsenalTier, to chat: Chat) -> ArsenalTier { needsPresence(tier, chat) ? .own : tier }

    func deviceNotCarried(_ chat: Chat) { deviceEnded.insert(chat.id) }
}
