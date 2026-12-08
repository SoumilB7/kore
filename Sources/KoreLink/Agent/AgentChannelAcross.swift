import Foundation
import HostClient
import KoreUI
import LinkProtocol
import src

/// A chat whose Arsenal is off, reached from another device (the owner, 2026-12-07, on Edge Cases'
/// FG2-2 and FG2-3): Device sees it, so it says when its transcript is read from there (one quiet
/// line, at most hourly), and it's closed or archived from there only once the owner allows it on
/// a card. Stop and the rest are as they were.
extension AgentChannel {
    /// The least time between two "read by" lines in one chat.
    static let readCueEvery: TimeInterval = 60 * 60
    /// Each chat's last "read by" line, by its id.
    static var readCues: [UUID: Date] = [:]

    /// Where `chat` runs, as a line names it: its box's name, or this Mac.
    static func deviceName(_ chat: Chat) -> String { chat.device.map { NodeNames.name($0.alias) } ?? "this Mac" }

    /// `chat`'s transcript was just read by this caller: from another device, with its Arsenal
    /// off, a quiet line in it says who, once an hour at most.
    func readFromAfar(_ chat: Chat, _ client: Client) {
        guard AgentGrants.tier(chat: chat.id.uuidString) == .off, let caller = callerChat(client), !Self.sameDevice(caller.device, chat.device) else { return }
        let now = Arsenal.shared.now()
        if let last = Self.readCues[chat.id], now.timeIntervalSince(last) < Self.readCueEvery { return }
        Self.readCues[chat.id] = now
        chat.note("Read by \u{201C}\(AgentReads.title(caller.title))\u{201D} on \(Self.deviceName(caller))")
        log("arsenal-read-across", client, ["caller": client.callerClass, "chat": client.chat, "target": chat.id.uuidString])
    }

    /// Closing or archiving `chat` (`verb`: "close", "archive"): from another device, with its
    /// Arsenal off, the owner's card first; one this caller opened is its own to close. True: go
    /// on now. False: a card asks, and `then` runs if the owner allows it, the chat still this
    /// caller's to take away; else the call is refused.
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
            // As things are now: still there, still this caller's to reach.
            guard let chat, let caller, AgentReads.workspace(of: chat) != nil else {
                return self.fail(client, id, .noChat, "That chat closed while the owner was asked.")
            }
            guard self.onDevice(chat, of: caller, client, id) else { return }
            then()
        }
        return false
    }

    /// The owner's card: which chat, what's asked, by which chat where.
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
