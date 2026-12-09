import AgentTools
import AppKit
import Darwin
import Foundation
import HostClient
import KoreCore
import KoreUI
import LinkProtocol
import src
import Tailnet

/// Kore's agent channel (`z-docs/agent-protocol.md`): the socket the `kore` command and agents in
/// Kore's chats read Kore through, apart from the local link. It exists only while the master
/// switch is on and some grant is live (`AgentGrants`); otherwise there's no socket, queue,
/// observer or timer. Each connection names its caller once, from the kernel and Kore's records
/// (`AgentCaller`), and each command is checked against that caller's tier as it is then.
@MainActor
package final class AgentChannel {
    /// The channel open now; nil while closed.
    package private(set) static var current: AgentChannel?

    /// `~/Library/Application Support/Kore/agent` (`KoreFolders`); tests and storylines use their own.
    package static var directory: URL = KoreReach.defaultDirectory {
        // Chats launched from now on are told of a socket other than the default (`KoreReach`).
        didSet { KoreReach.socket = directory.appendingPathComponent(socketName).path }
    }
    package static let socketName = "kore.sock"

    /// Commands a caller may run a minute (`ArsenalRules`, kore-host's too).
    static let perMinute = ArsenalRules.perMinute
    /// Lines a caller may send past `perMinute`, each answered, before its connection ends.
    static let strikes = ArsenalRules.strikes
    /// Log lines a caller may cause a minute; the rest are one `agent-throttled` line.
    static let logLinesPerMinute = 120
    /// The commands served. Tests add one above Own to reach `.tier` from it.
    static var commands = AgentCommand.all

    package let socketPath: String
    private let queue = DispatchQueue(label: "dev.kore.agent")
    private let listener: AgentListener
    private let slots = AgentSlots()
    var clients: [UUID: Client] = [:]
    /// Each caller's budget (a chat's, or every external caller's together), for this opening.
    /// Commands a minute, by caller (tests clear it between table rows).
    var limits: [String: RateLimiter] = [:]
    private var strikesLeft: [String: RateLimiter] = [:]
    private var logBudgets: [String: RateLimiter] = [:]
    private var throttleLogged: [String: Date] = [:]
    /// Drive's limits per caller: messages a minute, new chats an hour, and the chats it made
    /// that are open now.
    static let sendsPerMinute = ArsenalRules.sendsPerMinute
    static let newPerHour = ArsenalRules.newPerHour
    static let madeOpen = ArsenalRules.madeOpen
    /// The longest a `chat.wait` holds, in seconds.
    static let waitMax = ArsenalRules.waitMax
    var sendBudgets: [String: RateLimiter] = [:]
    var newBudgets: [String: RateLimiter] = [:]
    var made: [String: NSHashTable<Chat>] = [:]
    var dirty = Set<String>()
    var flushDue = false
    private var quitObserver: NSObjectProtocol?

    /// Sends that wait for a chat being woken, by its window and History id: the first opens it,
    /// the rest go after it in the order they came, so one chat opens once and its messages keep
    /// their order however close together they arrive.
    var waking: [WakeKey: [(Result<(chat: Chat, opened: Bool), ArsenalRefusal>) -> Void]] = [:]

    /// Each window's last wake lookup: the next waits for it.
    var wakeLookups: [ObjectIdentifier: (token: UUID, task: Task<Void, Never>)] = [:]

    final class Client {
        let token: UUID
        /// A caller on the socket, or a chat on a box (one call, its lines to `answer`).
        let connection: AgentConnection?
        let peer: AgentCaller.Peer?
        let answer: ((Data) -> Void)?
        /// Set by its hello: the chat it runs in, or nil for an external caller.
        var named = false
        var chat: String?
        /// A service's grant (`kore allow <name> --service`): it sends, nothing else.
        var service: String?
        var servicePass = ""
        var follows: [String: Follow] = [:]
        /// `chat.wait`s, by the chat waited on.
        var waits: [String: Wait] = [:]

        struct Wait {
            /// The command's id, which its result carries.
            let id: String
            let token = UUID()
        }

        struct Follow {
            /// The `tx.follow` command's id, which its events carry.
            let id: String
            var marks: [UUID: Int] = [:]
            var state: String
        }

        init(token: UUID, connection: AgentConnection, peer: AgentCaller.Peer) {
            self.token = token
            self.connection = connection
            self.peer = peer
            answer = nil
        }

        /// A box chat's call (link 1.6): named by the Mac's records, not by a hello.
        init(token: UUID, chat: String, answer: @escaping (Data) -> Void) {
            self.token = token
            connection = nil
            peer = nil
            self.answer = answer
            self.chat = chat
            named = true
        }

        /// One line to it.
        func send(_ line: @escaping @Sendable () -> Data) {
            if let connection { connection.send(line) } else { answer?(line()) }
        }

        /// `last`, then the end of it.
        func finish(after last: Data) {
            if let connection { connection.finish(after: last) } else { answer?(last) }
        }

        /// A box chat's call its box counts (F39): its budgets here are this call's alone.
        var uncounted = false

        var key: String {
            if uncounted { return "box-call:" + token.uuidString }
            return service.map { "service:" + $0 } ?? chat.map { "chat:" + $0 } ?? "external"
        }
        var callerClass: String { service != nil ? "service" : chat == nil ? "external" : "chat" }
    }

    // MARK: Opening and closing

    /// Opens or closes the socket to match the switch and the grants.
    package static func sync() {
        // A chat's work for another ends: that chat told, open and with its Arsenal on (`arsenalReportDone`).
        // One open with its Arsenal off keeps it (its tab's dot) until its Arsenal is on; one
        // closed keeps it in its record until it's open again; a day at most (`arsenalHoldReport`).
        Chat.arsenalReportSend = { to, from, report in
            guard let sender = AgentReads.chatsByID()[to.uuidString] else {
                if let key = from.arsenalReportKey { Chat.arsenalReportHold?(key, report) }
                return
            }
            if AgentGrants.tier(chat: sender.id.uuidString) != .off, sender.takesReportsNow { sender.arsenalQueueReport(report) } else { sender.arsenalHoldReport(report) }
        }
        Chat.arsenalReportHold = { key, report in
            if let sender = Chat.arsenalChat?(key) {
                sender.arsenalHoldReport(report)
                sender.arsenalReportsBack()
            } else {
                Chat.arsenalHoldReport(report, recordKey: key)
            }
        }
        // A report's sender after a relaunch: the open chat its key names.
        Chat.arsenalChat = { key in AgentReads.chatsByID().values.first { ArsenalKeys.same($0.arsenalSenderKey, key) } }
        // A rollback cut turns of a chat (`Chat.afterRollback`): the tabs it opened in them stop
        // reporting to it and are no longer its; its asks from them end. Those still working go
        // back, for Stop them · Keep.
        Chat.arsenalRolledBack = { chat, cut in
            let key = Workspace.openerKey(chat)
            var working: [Chat] = []
            for other in AgentReads.chatsByID().values where other !== chat {
                guard ArsenalHelpers.opened(other.opener, by: key, in: cut) else { continue }
                if other.arsenalReportTo == chat.id { other.arsenalReportTo = nil }
                other.opener = nil
                if other.isBusy || other.queuedCount > 0 { working.append(other) }
            }
            ArsenalAsks.shared.cancel(asker: chat.id.uuidString, turns: cut)
            return working
        }
        // A chat's agent archived it (`kore_archive .`): its turn has ended now.
        Chat.arsenalArchiveSelf = { chat in
            guard let window = AgentReads.workspace(of: chat) else { return }
            Task { @MainActor in
                if case .failure(let refusal) = await window.arsenalArchive(chat) { chat.note("Not archived: " + refusal.message) }
            }
        }
        if AgentGrants.wanted {
            guard current == nil else { return }
            do {
                current = try AgentChannel(directory: directory)
            } catch {
                UILog.event("agent-open-failed", ["errno": "\((error as? AgentListener.Failure).map { "\($0)" } ?? "?")"])
            }
        } else {
            current?.close(.stopped)
        }
    }

    private init(directory: URL) throws {
        socketPath = directory.appendingPathComponent(Self.socketName).path
        listener = try AgentListener(path: socketPath, queue: queue)
        let slots = self.slots
        listener.start { [weak self] fd in
            // On the channel's queue: who it is comes from the kernel before anything is read, and
            // whether it gets a place before it costs the main thread anything.
            guard let who = AgentCaller.identity(fd) else {
                Darwin.close(fd)
                return
            }
            guard slots.take(who.pid) else {
                Self.turnAway(fd, Self.tooMany)
                if slots.noteTurnedAway() { LinkHost.onMain { UILog.event("agent-throttled", ["what": "connections"]) } }
                return
            }
            guard let peer = AgentCaller.peer(fd, pid: who.pid, token: who.token) else {
                slots.release(who.pid)
                Self.turnAway(fd, Self.unknownProcess)
                return
            }
            LinkHost.onMain {
                if let self { self.accepted(fd, peer) } else { Darwin.close(fd) }
            }
        }
        // A chat closing ends its follows and its own callers, and its grant: once it's out of
        // its window (after this turn of the run loop).
        AgentTaps.closed = { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { AgentChannel.current?.chatsClosed() } }
        }
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentChannel.current?.close(.stopped) }
        }
        UILog.event("agent-open")
    }

    /// What a connection turned away on the queue is told. Made once: this path is what a process
    /// reconnecting in a loop keeps hitting.
    private nonisolated static let tooMany = encode(AgentBye(code: .rateLimited, message: AgentTools.tooManyLine)) + Data([0x0A])
    private nonisolated static let unknownProcess = encode(AgentBye(code: .mismatch, message: "Kore couldn't tell which process this is.")) + Data([0x0A])
    /// A caller that reaches the socket as it goes (agent control just went off) is told so.
    private nonisolated static let switchedOff = encode(AgentBye(code: .stopped, message: "Agent control is off in Kore.")) + Data([0x0A])

    /// Says why, as far as the socket's buffer takes it without waiting, and closes.
    private nonisolated static func turnAway(_ fd: Int32, _ line: Data) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        Darwin.close(fd)
    }

    /// Closes every connection (with `bye`) and the socket, and lets go of every hook.
    package func close(_ code: AgentCode) {
        guard AgentChannel.current === self else { return }
        AgentChannel.current = nil
        let bye = Self.encode(AgentBye(code: code, message: "Agent control is off in Kore."))
        for client in clients.values { client.finish(after: bye) }
        clients = [:]
        listener.close()
        if let quitObserver { NotificationCenter.default.removeObserver(quitObserver) }
        quitObserver = nil
        AgentTaps.closed = nil
        followsChanged()
        UILog.event("agent-closed", ["code": code.rawValue])
    }

    /// A chat's access went off (`chat` nil: external callers'): its connections end, and whoever
    /// could read it only because of that access stops following it.
    func revoked(chat: String?) {
        for (key, client) in clients where client.named && client.chat == chat {
            client.finish(after: Self.encode(AgentBye(code: .stopped, message: "Kore access is off for this caller.")))
            clients[key] = nil
        }
        for client in clients.values where !client.follows.isEmpty || !client.waits.isEmpty {
            let readable = Set(AgentReads.readable(own: client.chat).map(\.id.uuidString))
            for (chatId, follow) in client.follows where !readable.contains(chatId) {
                send(client, AgentEvent(id: follow.id, chat: chatId, event: "gone"))
                client.follows[chatId] = nil
            }
            endWaits(client, keeping: readable)
        }
        followsChanged()
    }

    /// Some chat closed: each follow of a chat no longer open gets `gone`, a closed chat's own
    /// callers are let go, its grant drops, and with no grant left the socket closes.
    private func chatsClosed() {
        let open = AgentReads.chatsByID()
        for client in clients.values {
            for (chatId, follow) in client.follows where open[chatId] == nil {
                send(client, AgentEvent(id: follow.id, chat: chatId, event: "gone"))
                client.follows[chatId] = nil
            }
            endWaits(client, keeping: Set(open.keys))
        }
        AgentGrants.prune(open: Set(open.keys))
        for client in clients.values where client.named {
            if let chat = client.chat, open[chat] == nil { refuse(client, .stopped, "This chat closed.") }
        }
        followsChanged()
        if !AgentGrants.wanted { close(.stopped) }
    }

    // MARK: Connections

    private func accepted(_ fd: Int32, _ peer: AgentCaller.Peer) {
        let slots = self.slots
        let queue = self.queue
        func turnAway() {
            Darwin.close(fd)
            queue.async { slots.release(peer.pid) }
        }
        guard AgentChannel.current === self else { return turnAway() }
        // A grant whose chat has closed counts no more; with none left, the socket goes.
        AgentGrants.prune(open: Set(AgentReads.chatsByID().keys))
        guard AgentGrants.wanted else {
            // Its hello may be in already: `SocketEnd` sends the bye and reads to its end, so a
            // close with that unread doesn't reset the line away.
            SocketEnd.start(fd, owed: Self.switchedOff)
            queue.async { slots.release(peer.pid) }
            close(.stopped)
            return
        }
        let token = UUID()
        let pid = peer.pid
        let holder = ConnectionHolder()
        let connection = AgentConnection(
            fd: fd, queue: queue, token: peer.token, peerToken: { LinkIdentity.peerToken($0) },
            onLines: { [weak self] lines in
                LinkHost.onMain {
                    self?.received(lines, token)
                    holder.connection?.batchDone()
                }
            },
            onMoved: { [weak self] in LinkHost.onMain { self?.moved(token) } },
            onClose: { [weak self] in LinkHost.onMain { self?.dropped(token) } },
            onGone: { slots.release(pid) })
        holder.connection = connection
        newestConnection = connection
        clients[token] = Client(token: token, connection: connection, peer: peer)
        connection.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + AgentProto.helloWithin) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let client = self.clients[token], !client.named else { return }
                self.refuse(client, .invalid, "No hello.")
            }
        }
    }

    /// Lets a connection's callbacks reach it, once it's made.
    private final class ConnectionHolder: @unchecked Sendable {
        weak var connection: AgentConnection?
    }

    /// Another process is using this connection: it isn't who Kore named.
    private func moved(_ token: UUID) {
        guard let client = clients[token] else { return }
        refuse(client, .mismatch, "Another process took over this connection.")
    }

    private func dropped(_ token: UUID) {
        guard let client = clients.removeValue(forKey: token) else { return }
        if !client.follows.isEmpty || !client.waits.isEmpty { followsChanged() }
    }

    func refuse(_ client: Client, _ code: AgentCode, _ message: String) {
        clients[client.token] = nil
        client.finish(after: Self.encode(AgentBye(code: code, message: message)))
        log("agent-refused", client, ["caller": client.callerClass, "chat": client.chat, "code": code.rawValue])
        if !client.follows.isEmpty || !client.waits.isEmpty { followsChanged() }
    }

    /// Writes a log line a caller caused, while its budget lasts: after that one line a minute
    /// says so, so a caller can't write the audit trail out of the log.
    func log(_ event: String, _ client: Client, _ fields: KeyValuePairs<String, String?>) {
        if logBudgets[client.key, default: RateLimiter(limit: Self.logLinesPerMinute, per: 60)].take() {
            UILog.event(event, fields)
        } else {
            throttled(client)
        }
    }

    private func throttled(_ client: Client) {
        let now = Date()
        guard now.timeIntervalSince(throttleLogged[client.key] ?? .distantPast) >= 60 else { return }
        throttleLogged[client.key] = now
        UILog.event("agent-throttled", ["caller": client.callerClass, "chat": client.chat, "what": "commands"])
    }

    private func received(_ lines: [Data], _ token: UUID) {
        for line in lines {
            guard AgentChannel.current === self, let client = clients[token] else { return }
            guard client.named else {
                guard let message = try? JSONDecoder().decode(AgentIn.self, from: line) else {
                    return refuse(client, .invalid, "Not a JSON object.")
                }
                hello(message, client)
                continue
            }
            // Every line counts, whatever it holds, before anything looks inside it.
            guard limits[client.key, default: RateLimiter(limit: Self.perMinute, per: 60)].take() else {
                guard strikesLeft[client.key, default: RateLimiter(limit: Self.strikes, per: 60)].take() else {
                    return refuse(client, .rateLimited, Self.message(.rateLimited))
                }
                throttled(client)
                let id = (try? JSONDecoder().decode(AgentIn.self, from: line))?.id ?? ""
                send(client, AgentResult<AgentEmpty>(id: id, ok: false, code: .rateLimited, message: Self.message(.rateLimited)))
                continue
            }
            guard let message = try? JSONDecoder().decode(AgentIn.self, from: line) else {
                send(client, AgentResult<AgentEmpty>(id: "", ok: false, code: .invalid, message: "Not a JSON object."))
                continue
            }
            guard message.type == "cmd", let id = message.id, let name = message.cmd else {
                send(client, AgentResult<AgentEmpty>(id: message.id ?? "", ok: false, code: .invalid, message: "Expected a command."))
                continue
            }
            command(id, name, message.args ?? AgentArgs(), client)
        }
    }

    // MARK: Hello

    private func hello(_ message: AgentIn, _ client: Client) {
        guard message.type == "hello" else { return refuse(client, .invalid, "Say hello first.") }
        guard message.proto == AgentProto.version else { return refuse(client, .version, "Kore speaks agent protocol \(AgentProto.version).") }
        let verdict = AgentCaller.verdict(ancestors: client.peer?.ancestors ?? [], pass: message.pass, clis: AgentPasses.shared.pids())
        if message.service != nil || message.allow != nil {
            // Its pass is the service's, not a chat's: under no chat's CLI is what counts.
            let outside = AgentCaller.verdict(ancestors: client.peer?.ancestors ?? [], pass: nil, clis: AgentPasses.shared.pids())
            if let allow = message.allow { return serviceAllowHello(allow, verdict: outside, client) }
            return serviceHello(message.service ?? "", pass: message.pass, verdict: outside, client)
        }
        // The socket stays open for services while Arsenal's switch is off: no one else is let in.
        guard AgentGrants.enabled else { return refuse(client, .denied, Self.offLine) }
        switch verdict {
        case .mismatch:
            return refuse(client, .mismatch, "This caller's pass doesn't match the chat it runs in.")
        case .external:
            guard AgentGrants.external != .off else {
                return refuse(client, .denied, "Only Kore's chats with Kore access can use this for now.")
            }
            client.named = true
        case .chat(let pass):
            guard let chat = AgentReads.chatsByID().values.first(where: { $0.agentPass == pass }) else {
                return refuse(client, .denied, "That chat isn't open in Kore.")
            }
            // Off: welcomed for its own reminder alone (`AgentCommand.atOff`); anything else is refused.
            client.chat = chat.id.uuidString
            client.named = true
        }
        let tier = tier(client)
        log("agent-hello", client, ["caller": client.callerClass, "chat": client.chat, "tier": tier.rawValue])
        send(client, AgentWelcome(caller: callerInfo(client), tier: tier, commands: Self.allowed(tier).map(\.name)))
    }

    func tier(_ client: Client) -> AgentTier {
        client.chat.map { AgentGrants.tier(chat: $0) } ?? AgentGrants.external
    }

    private func callerInfo(_ client: Client) -> AgentCallerInfo {
        let chat = client.chat.flatMap { AgentReads.chatsByID()[$0] }
        return AgentCallerInfo(
            class: client.callerClass, chat: client.chat, short: client.chat.map(AgentReads.short), title: chat.map { AgentReads.title($0.title) },
            device: chat.flatMap { AgentReads.deviceId($0.device) })
    }

    // MARK: Commands

    private func command(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) {
        lastResult = "ok"
        if client.service != nil { return serviceCommand(id, name, args, client) }
        var target: String?
        // A chat at Off: its own reminder only; a reminder's command on another chat is refused as
        // Off, the connection kept; anything else as before the welcome, and the connection closed.
        let atOff = tier(client) == .off && client.chat != nil
        let code: AgentCode? = {
            let tier = tier(client)
            guard tier != .off else {
                guard client.chat != nil, AgentCommand.atOff.contains(where: { $0.name == name }) else { return .stopped }
                return ownAtOff(name, args, client) ? nil : .denied
            }
            return AgentCommand.refusal(name, tier: tier, among: Self.commands)
        }()
        if atOff, code == .stopped || code == .denied {
            fail(client, id, .denied, Self.offLine)
        } else if code == .tier, name == AgentCommand.new.name, args.folder != nil {
            fail(client, id, .tier, AgentTools.folderTierLine(has: tier(client).rawValue))
        } else if let code {
            fail(client, id, code, Self.message(code))
        } else {
            target = run(id, name, args, client)
            // Done, and not taken back by a rollback: kept for its "Still done" line.
            if lastResult == "ok", let kind = Self.deeds[name], let caller = callerChat(client) { caller.arsenalDid(kind) }
        }
        // One line per command: who, which, on what, and how it went. Never text.
        // A command's name only if it's one of Kore's: what a caller typed isn't logged.
        let known = Self.commands.contains { $0.name == name } ? name : "unknown"
        log("agent-cmd", client, ["caller": client.callerClass, "chat": client.chat, "cmd": known, "target": target, "result": lastResult])
        if code == .stopped { atOff ? refuse(client, .denied, Self.offLine) : refuse(client, .stopped, Self.message(.stopped)) }
    }

    /// What a welcome lists at `tier`: at Off, a chat's own reminder's commands.
    static func allowed(_ tier: AgentTier) -> [AgentCommand] { tier == .off ? AgentCommand.atOff : AgentCommand.allowed(tier) }

    /// An Off chat's call names its own chat: none named, `.`, or a ref that finds it (the list
    /// is its own).
    private func ownAtOff(_ name: String, _ args: AgentArgs, _ client: Client) -> Bool {
        guard name != AgentCommand.reminders.name, let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref != "." else { return true }
        guard case .chat(let found) = lookup(ref, client, in: nil).found else { return false }
        return found == client.chat
    }

    /// The last command's outcome, for its log line.
    var lastResult = "ok"

    /// The commands a rollback can't take back, answered as they're done (a message counts once
    /// its chat takes it: `delivered`).
    private static let deeds: [String: ArsenalDeed.Kind] = [
        AgentCommand.close.name: .close, AgentCommand.closeWindow.name: .close, AgentCommand.rename.name: .rename, AgentCommand.model.name: .model,
        AgentCommand.mode.name: .mode, AgentCommand.remind.name: .remind,
    ]

    /// Runs an allowed command; returns the chat it read, for the log.
    private func run(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) -> String? {
        let own = client.chat
        switch name {
        case AgentCommand.whoami.name:
            send(client, AgentResult(id: id, ok: true, data: AgentWhoami(caller: callerInfo(client), tier: tier(client))))
        case AgentCommand.caps.name:
            let tier = tier(client)
            send(client, AgentResult(id: id, ok: true, data: AgentCaps(tier: tier, commands: AgentCommand.allowed(tier).map(\.name))))
        case AgentCommand.chats.name:
            let windows = AgentReads.windows(own: own, scope: args.window)
            if let scope = args.window, windows.isEmpty {
                fail(client, id, .noWindow, "No Kore window is called \(scope.prefix(64)).")
                return nil
            }
            send(client, AgentResult(id: id, ok: true, data: AgentChats(chats: AgentReads.chats(own: own, scope: args.window), windows: windows)))
        case AgentCommand.cards.name:
            let chats: [Chat]
            if args.chat != nil {
                guard let chat = resolve(args.chat, client, id) else { return nil }
                chats = [chat]
            } else {
                chats = AgentReads.readable(own: own)
            }
            send(client, AgentResult(id: id, ok: true, data: AgentCards(cards: chats.flatMap(AgentReads.cards))))
            return chats.count == 1 ? chats[0].id.uuidString : nil
        case AgentCommand.show.name:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            send(client, AgentResult(id: id, ok: true, data: AgentReads.detail(chat, own: own)))
            return chat.id.uuidString
        case AgentCommand.read.name:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            send(client, AgentResult(id: id, ok: true, data: AgentReads.rows(chat, last: args.last, before: args.before)))
            readFromAfar(chat, client)
            return chat.id.uuidString
        case AgentCommand.follow.name:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            follow(chat, id, args, client)
            readFromAfar(chat, client)
            return chat.id.uuidString
        case AgentCommand.unfollow.name:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            client.follows[chat.id.uuidString] = nil
            followsChanged()
            send(client, AgentResult<AgentEmpty>(id: id, ok: true))
            return chat.id.uuidString
        case AgentCommand.open.name:
            return openChat(args, client, id)
        case AgentCommand.history.name:
            guard let workspace = window(args, client, id) else { return nil }
            let data = AgentReads.history(workspace, query: args.query, archived: args.archived ?? false, offset: args.offset ?? 0)
            send(client, AgentResult(id: id, ok: true, data: data))
        case AgentCommand.options.name:
            guard let chat = changeable(args, client, id) else { return nil }
            let o = chat.arsenalOptions(under: callerChat(client))
            send(client, AgentResult(id: id, ok: true, data: AgentOptions(
                chat: chat.id.uuidString,
                models: o.models.map { .init(id: $0.id, name: $0.name, efforts: $0.efforts) }, model: o.model, effort: o.effort,
                modes: o.modes.map { .init(id: $0.id, label: $0.label, allowed: $0.allowed) }, mode: o.mode, fast: o.fast)))
            return chat.id.uuidString
        case AgentCommand.rename.name, AgentCommand.model.name, AgentCommand.effort.name, AgentCommand.mode.name:
            // A lower mode takes power away: it reaches a chat freer than the caller too, a raise never.
            guard let chat = changeable(args, client, id, takesAway: name == AgentCommand.mode.name) else { return nil }
            guard let value = args.to, !value.isEmpty, value.utf8.count <= 1024 else {
                fail(client, id, .invalid, "Say what to set it to.")
                return chat.id.uuidString
            }
            if name == AgentCommand.mode.name, chat.id.uuidString != client.chat, let own = callerChat(client), !chat.noFreer(than: own), !chat.arsenalLowers(to: value) {
                fail(client, id, .notOwn, chat.freerLine(than: own))
                return chat.id.uuidString
            }
            let outcome = switch name {
            case AgentCommand.rename.name: chat.arsenalRename(value, taken: AgentReads.chatsByID().values.filter { $0 !== chat }.map(\.title))
            case AgentCommand.model.name: chat.arsenalModel(value)
            case AgentCommand.effort.name: chat.arsenalEffort(value)
            default: chat.arsenalMode(value, under: callerChat(client))
            }
            done(outcome, chat, client, id)
            return chat.id.uuidString
        case AgentCommand.fast.name:
            guard let chat = changeable(args, client, id) else { return nil }
            guard let on = args.on else {
                fail(client, id, .invalid, "Say on or off.")
                return chat.id.uuidString
            }
            done(chat.arsenalFast(on), chat, client, id)
            return chat.id.uuidString
        case AgentCommand.planAllow.name:
            guard let on = args.on else {
                fail(client, id, .invalid, "Say on or off.")
                return nil
            }
            // Off takes power away: it reaches a chat freer than the caller too.
            guard let chat = changeable(args, client, id, takesAway: !on) else { return nil }
            done(chat.arsenalPlanAllow(on, under: callerChat(client)), chat, client, id)
            return chat.id.uuidString
        case AgentCommand.compact.name:
            guard let chat = changeable(args, client, id) else { return nil }
            done(chat.arsenalCompact(), chat, client, id)
            return chat.id.uuidString
        case AgentCommand.autoCompact.name:
            guard let chat = changeable(args, client, id) else { return nil }
            guard let point = args.point, !point.isEmpty, point.utf8.count <= 16 else {
                fail(client, id, .invalid, "Say a point: 50, 60, 70, 80, 90 or off.")
                return chat.id.uuidString
            }
            done(chat.arsenalAutoCompact(point), chat, client, id)
            return chat.id.uuidString
        case AgentCommand.remind.name:
            guard let chat = remindable(args, client, id) else { return nil }
            if [args.after, args.at, args.note].contains(where: { ($0?.utf8.count ?? 0) > 1024 }) {
                fail(client, id, .invalid, "Too long: say when, and a note of \(Chat.remindNoteMax) characters at most.")
                return chat.id.uuidString
            }
            let by = callerChat(client).map { AgentReads.title($0.title) } ?? "an agent"
            done(chat.arsenalRemind(after: args.after, at: args.at, note: args.note, by: by, mine: chat.id.uuidString == client.chat), chat, client, id)
            return chat.id.uuidString
        case AgentCommand.unremind.name:
            guard let chat = remindable(args, client, id) else { return nil }
            done(chat.arsenalUnremind(mine: chat.id.uuidString == client.chat), chat, client, id)
            return chat.id.uuidString
        case AgentCommand.reminders.name:
            // At Off, only its own.
            let chats = tier(client) == .off ? callerChat(client).map { [$0] } ?? [] : AgentReads.readable(own: own)
            send(client, AgentResult(id: id, ok: true, data: AgentReminders(reminders: chats.compactMap(AgentReads.reminder))))
        case AgentCommand.new.name:
            return newChat(args, client, id)
        case AgentCommand.fork.name:
            return forkChat(args, client, id)
        case AgentCommand.wait.name:
            return wait(args, client, id)
        case AgentCommand.send.name:
            return sendChat(args, client, id)
        case AgentCommand.stop.name:
            guard let chat = other(args, client, id, takesAway: true) else { return nil }
            let running = chat.isBusy
            chat.stop()
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chat.id.uuidString, message: running ? "Stopped." : "Nothing was running.")))
            return chat.id.uuidString
        case AgentCommand.close.name:
            return closeChat(args, client, id)
        case AgentCommand.archive.name:
            return archiveChat(args, client, id, on: true)
        case AgentCommand.closeWindow.name:
            return closeWindow(args, client, id)
        case AgentCommand.unarchive.name:
            return archiveChat(args, client, id, on: false)
        case AgentCommand.ask.name:
            return askChat(args, client, id)
        case AgentCommand.reply.name:
            return replyAsk(args, client, id)
        case AgentCommand.fetch.name:
            return fetchFile(args, client, id)
        case AgentCommand.arrange.name:
            return arrangeTabs(args, client, id)
        case AgentCommand.showTab.name:
            guard let chat = changeable(args, client, id) else { return nil }
            guard let workspace = AgentReads.workspace(of: chat), workspace.arsenalShow(chat) else {
                fail(client, id, .noChat, "That chat has no tab of its own (it's on a board).")
                return chat.id.uuidString
            }
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chat.id.uuidString, message: "In front.")))
            return chat.id.uuidString
        case AgentCommand.answer.name:
            guard let chat = other(args, client, id) else { return nil }
            guard let card = args.card, card.utf8.count <= 256, (args.answers ?? []).allSatisfy({ $0.utf8.count <= 4096 }), (args.answers ?? []).count <= 16 else {
                fail(client, id, .invalid, "Name the card, and give an answer per question or deny.")
                return chat.id.uuidString
            }
            let outcome = chat.arsenalAnswer(
                card, args.answers ?? [], deny: args.deny ?? false, allow: args.allow ?? false, always: args.always ?? false, by: callerChat(client),
                tier: ArsenalTier(rawValue: tier(client).rawValue))
            done(outcome, chat, client, id)
            return chat.id.uuidString
        default:
            fail(client, id, .unknownCommand, Self.message(.unknownCommand))
        }
        return nil
    }

    // MARK: Lines

    /// Encoded and masked on the channel's queue: a page of long rows costs the main thread
    /// nothing. Every line a caller gets comes through `encode`.
    /// Every line to a caller. A result to a chat's agent carries the reports waiting for that
    /// chat (`Chat.arsenalTakeReports`): given once, then chips in its transcript.
    func send(_ client: Client, _ value: some Encodable & Sendable) {
        guard let chat = callerChat(client), !chat.pendingReports.isEmpty else {
            client.send { Self.encode(value) }
            return
        }
        let line = Self.encode(value)
        guard let carried = Self.carrying(line, reports: { chat.arsenalTakeReports() }) else {
            client.send { line }
            return
        }
        client.send { carried }
    }

    /// A report as a result carries it: its chat, how its work ended, its last line, and the line
    /// the agent reads (`AgentTools.reportsNote`).
    static func reportObject(_ report: MessageSender) -> [String: Any] {
        var object: [String: Any] = ["name": report.name, "short": report.short, "outcome": report.outcome?.rawValue ?? "", "line": report.item ?? ""]
        if let last = report.last { object["last"] = last }
        return object
    }

    /// `line` with `reports` on it, when it's a result (nil otherwise, nothing taken).
    static func carrying(_ line: Data, reports: () -> [MessageSender]) -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], object["type"] as? String == "result" else { return nil }
        let taken = reports()
        guard !taken.isEmpty else { return nil }
        object["reports"] = taken.map(Self.reportObject)
        return try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    nonisolated static func encode(_ value: some Encodable) -> Data { ArsenalRules.encode(value) }

    // MARK: A chat on a box

    /// A caller's budgets, let go (one box call's, once answered).
    func forgetBudgets(_ key: String) {
        limits[key] = nil
        strikesLeft[key] = nil
        sendBudgets[key] = nil
        newBudgets[key] = nil
    }

    /// One tool call from a box chat's agent (link 1.6, `AgentBoxCalls`): run as a caller in that
    /// chat would run it, against the chat's tier and its limits, and answered with the line its
    /// command's result (or refusal) would be. Its lines go nowhere else.
    func boxCall(chat: String, _ name: String, _ args: [String: Any], counted: Bool = true) async -> Data {
        await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            // As many at once as a chat on the Mac holds connections (`AgentSlots.perProcess`).
            guard clients.values.filter({ $0.connection == nil && $0.chat == chat }).count < AgentSlots.perProcess else {
                return done.resume(returning: Self.encode(AgentBye(code: .rateLimited, message: AgentTools.tooManyLine)))
            }
            let token = UUID()
            var answered = false
            let client = Client(token: token, chat: chat) { [weak self] line in
                guard !answered else { return }
                answered = true
                self?.clients[token] = nil
                // An uncounted call's own budgets go with it.
                if !counted { self?.forgetBudgets("box-call:" + token.uuidString) }
                done.resume(returning: line)
            }
            client.uncounted = !counted
            clients[token] = client
            // A chat whose access went off since the call was made: only its own reminder goes on.
            guard tier(client) != .off || AgentCommand.atOff.contains(where: { $0.name == name }) else { return refuse(client, .denied, Self.offLine) }
            let line = (try? JSONSerialization.data(withJSONObject: ["type": "cmd", "id": Self.boxCallID, "cmd": name, "args": args])) ?? Data()
            received([line], token)
            // A result to come (a wait, a fork) holds its client; one that never comes isn't left
            // waiting when the channel closes.
            if !answered, clients[token] == nil { client.finish(after: Self.encode(AgentBye(code: .stopped, message: Self.message(.stopped)))) }
            // kore-host gives up after this: let go then, as a Mac caller's connection closes at its
            // timeout, so a result that never comes doesn't hold one of its places.
            guard !answered else { return }
            let seconds = AgentTools.answerWait(name, args) + AgentTools.linkMargin
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.clients[token] != nil else { return }
                    client.finish(after: Self.encode(AgentBye(code: .refused, message: AgentTools.noAnswerLine)))
                    self.followsChanged()
                }
            }
        }
    }

    static let boxCallID = "box"

    // MARK: For tests and storylines

    /// Connections open now.
    package var connections: Int { clients.count }
    /// The last connection made, while anything holds it: tests see it go.
    weak var newestConnection: AgentConnection?
    /// Callers named by their hello, as `chat:<id>` or `external`.
    package var callers: [String] { clients.values.filter(\.named).map(\.key).sorted() }
}
