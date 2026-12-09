import Foundation
import HostClient
import KoreUI
import LinkProtocol
import src

extension AgentChannel {
    static let readCueEvery: TimeInterval = 60 * 60
    static var readCues: [UUID: Date] = [:]

    static func deviceName(_ chat: Chat) -> String { chat.device.map { NodeNames.name($0.alias) } ?? "this Mac" }

    func readFromAfar(_ chat: Chat, _ client: Client) {
        guard AgentGrants.tier(chat: chat.id.uuidString) == .off, let caller = callerChat(client), !Self.sameDevice(caller.device, chat.device) else { return }
        let now = Arsenal.shared.now()
        if let last = Self.readCues[chat.id], now.timeIntervalSince(last) < Self.readCueEvery { return }
        Self.readCues[chat.id] = now
        chat.note("Read by \u{201C}\(AgentReads.title(caller.title))\u{201D} on \(Self.deviceName(caller))")
        log("arsenal-read-across", client, ["caller": client.callerClass, "chat": client.chat, "target": chat.id.uuidString])
    }

    func ownerFirst(_ verb: String, _ chat: Chat, _ client: Client, _ id: String, then: @escaping @MainActor () -> Void) -> Bool {
        guard AgentGrants.tier(chat: chat.id.uuidString) == .off, let caller = callerChat(client), !Self.sameDevice(caller.device, chat.device),
            !chat.isHelper(of: Workspace.openerKey(caller))
        else { return true }
        let title = AgentReads.title(chat.title)
        log("arsenal-owner-card", client, ["caller": client.callerClass, "chat": client.chat, "target": chat.id.uuidString, "what": verb])
        Self.serviceAsks().ask(Self.takeAwayCard(verb, chat, by: caller)) { [weak self, weak client, weak chat, weak caller] answer in
            guard let self, let client, AgentChannel.current === self else { return }
            guard answer == .allow else {
                let why = answer == .timeout ? "the owner didn't answer its card" : answer == .gone ? "its card went" : "the owner said no"
                return self.fail(client, id, .refused, "Not \(verb == "close" ? "closed" : "archived"): \(why). \u{201C}\(title)\u{201D} stays.")
            }
            guard let chat, let caller, AgentReads.workspace(of: chat) != nil else {
                return self.fail(client, id, .noChat, "That chat closed while the owner was asked.")
            }
            guard self.onDevice(chat, of: caller, client, id) else { return }
            then()
        }
        return false
    }

    static func takeAwayCard(_ verb: String, _ chat: Chat, by caller: Chat) -> DeviceCardInfo {
        let title = AgentReads.title(chat.title)
        let asker = "\u{201C}\(AgentReads.title(caller.title))\u{201D} on \(deviceName(caller))"
        var info = DeviceCardInfo(
            title: "\(verb == "close" ? "Close" : "Archive") \u{201C}\(title)\u{201D}?",
            note: "\(asker) asks to \(verb) this chat. Its Arsenal is off, and it's on \(deviceName(chat)).",
            node: "", address: "", login: "", firstSeen: Arsenal.shared.now(), kind: caller.device == nil ? .mac : .box, name: title)
        info.facts = [
            .init("Chat", "\u{201C}\(title)\u{201D} · \(AgentReads.workspace(of: chat)?.windowName ?? chat.folder.lastPathComponent)"),
            .init("Asked by", asker),
        ]
        return info
    }
}
