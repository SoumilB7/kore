import AgentTools
import Foundation
import KoreCore
import KoreUI
import LinkProtocol
import src

/// A service on this Mac (`ServiceGrant`: `kore allow <name> --service`), sending with
/// `kore send --as <name>` through this socket: a program that isn't a chat, with a pass of its
/// own in a 0600 file beside the socket. Welcomed only from a process no chat's CLI runs (a chat
/// uses its own tools), it sends messages and does nothing else: no reads, no modes, no cards.
/// The grant's file decides on every command, so a `kore revoke` takes effect at the next one.
extension AgentChannel {
    /// This Mac's services: `services/` in the socket's folder (`kore` finds it beside the socket).
    static var serviceGrants: ServiceGrantStore { ServiceGrantStore(folder: directory.appendingPathComponent("services", isDirectory: true)) }

    static let serviceDeniedLine = "This service has no grant on this Mac: kore allow <name> --service, then send with --as <name>."
    static let serviceChatLine = "A chat sends with its own kore tools, never as a service."
    static let serviceOnlyLine = "A service sends messages only."

    /// The hello of a service: its grant, from a process outside every chat.
    func serviceHello(_ name: String, pass: String?, verdict: AgentCaller.Verdict, _ client: Client) {
        guard case .external = verdict else { return refuse(client, .denied, Self.serviceChatLine) }
        guard let pass, Self.serviceGrants.current(name, secret: pass) != nil else { return refuse(client, .denied, Self.serviceDeniedLine) }
        client.service = name
        client.servicePass = pass
        client.named = true
        log("agent-hello", client, ["caller": "service", "service": name])
        send(client, AgentWelcome(caller: AgentCallerInfo(class: "service", title: name), tier: .watch, commands: [AgentCommand.send.name]))
    }

    /// A service's command: `chat.send`, under its grant as its file says now.
    func serviceCommand(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) {
        guard let service = client.service else { return }
        var target: String?
        // Revoked, or made again with a new pass, since its hello.
        let revoked = Self.serviceGrants.current(service, secret: client.servicePass) == nil
        if revoked {
            fail(client, id, .denied, Self.serviceDeniedLine)
        } else if name != AgentCommand.send.name {
            fail(client, id, .denied, Self.serviceOnlyLine)
        } else {
            target = serviceSend(args, client, id)
        }
        let known = Self.commands.contains { $0.name == name } ? name : "unknown"
        log("agent-cmd", client, ["caller": "service", "service": service, "cmd": known, "target": target, "result": lastResult])
        // Revoked: its connection ends too.
        if revoked { refuse(client, .denied, Self.serviceDeniedLine) }
    }

    /// The message, to an open chat named by its id or its CLI session's (never a title), in any
    /// window; a chat that isn't open, from `folder`'s History, opened as History opens it.
    private func serviceSend(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let service = client.service, let grant = Self.serviceGrants.current(service, secret: client.servicePass) else { return nil }
        guard let text = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the message, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        if let refusal = Chat.arsenalRefusal(text) {
            fail(client, id, .refused, refusal.message)
            return nil
        }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            fail(client, id, .limit, "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
            return nil
        }
        guard let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 128 else {
            fail(client, id, .noChat, "Name the chat by its id.")
            return nil
        }
        let said = MessageSender.serviceText(service, text)
        let open = Array(AgentReads.chatsByID().values)
        let wanted = ref.lowercased()
        var found = open.filter { ShortID.names(wanted, $0.id.uuidString.lowercased()) }
        if found.isEmpty, wanted.count >= 8 { found = open.filter { $0.listedId.map { ShortID.names(wanted, $0.lowercased()) } ?? false } }
        if found.count > 1 {
            fail(client, id, .ambiguous, "Several chats have that id: give more of it.")
            return nil
        }
        if let chat = found.first {
            guard grant.reaches([chat.id.uuidString, chat.listedId]) else {
                fail(client, id, .denied, "This service sends only to \(grant.to ?? "").")
                return chat.id.uuidString
            }
            delivered(chat, said, lead: "", spend: true, named: false, reportTo: nil, when: Self.when(args), client, id)
            return chat.id.uuidString
        }
        guard wanted.count >= 8, wanted.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
            fail(client, id, .noChat, "A service names a chat by its id, never a title.")
            return nil
        }
        guard let folder = args.folder else {
            fail(client, id, .noChat, "No open chat has the id \u{201C}\(ref.prefix(40))\u{201D}: to open it from History, give its folder (--folder).")
            return nil
        }
        guard let window = Self.serviceWindow(folder) else {
            fail(client, id, .noWindow, "No Kore window has that folder open.")
            return nil
        }
        Task { @MainActor [weak self, weak client] in
            var past = await window.arsenalPast(fresh: false)
            if !past.contains(where: { ShortID.names(wanted, $0.id.lowercased()) }) { past = await window.arsenalPast(fresh: true) }
            guard let self, let client, AgentChannel.current === self else { return }
            let matches = past.filter { ShortID.names(wanted, $0.id.lowercased()) && !$0.archived }
            guard matches.count == 1, let summary = matches.first else {
                return self.fail(client, id, matches.isEmpty ? .noChat : .ambiguous, matches.isEmpty ? "No past chat in that folder has that id." : "Several past chats match that id: give more of it.")
            }
            guard grant.reaches([summary.id]) else { return self.fail(client, id, .denied, "This service sends only to \(grant.to ?? "").") }
            switch await window.arsenalOpen(session: summary.id, under: nil, quiet: true) {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let (chat, opened)):
                let lead = opened ? "Opened \u{201C}\(AgentReads.title(chat.title))\u{201D}. " : ""
                self.delivered(chat, said, lead: lead, spend: true, opened: opened, reportTo: nil, when: Self.when(args), client, id)
            }
        }
        return nil
    }

    /// The open window a service's `--folder` names: its path (`~` for the home), or a box's
    /// folder as `kore ls` shows it (`devbox:~/app`).
    static func serviceWindow(_ folder: String) -> Workspace? {
        let path = URL(fileURLWithPath: (folder as NSString).expandingTildeInPath).standardizedFileURL.path
        for window in AgentReads.workspaces() {
            let listed: String = window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path)
            if listed == folder { return window }
            if window.boxFolder == nil, window.folder.standardizedFileURL.path == path { return window }
        }
        return nil
    }
}
