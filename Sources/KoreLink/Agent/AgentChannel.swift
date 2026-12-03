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
    private var clients: [UUID: Client] = [:]
    /// Each caller's budget (a chat's, or every external caller's together), for this opening.
    private var limits: [String: RateLimiter] = [:]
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
    private var sendBudgets: [String: RateLimiter] = [:]
    private var newBudgets: [String: RateLimiter] = [:]
    private var made: [String: NSHashTable<Chat>] = [:]
    private var dirty = Set<String>()
    private var flushDue = false
    private var quitObserver: NSObjectProtocol?

    private final class Client {
        let token: UUID
        /// A caller on the socket, or a chat on a box (one call, its lines to `answer`).
        let connection: AgentConnection?
        let peer: AgentCaller.Peer?
        let answer: ((Data) -> Void)?
        /// Set by its hello: the chat it runs in, or nil for an external caller.
        var named = false
        var chat: String?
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

        var key: String { chat.map { "chat:" + $0 } ?? "external" }
        var callerClass: String { chat == nil ? "external" : "chat" }
    }

    // MARK: Opening and closing

    /// Opens or closes the socket to match the switch and the grants.
    package static func sync() {
        // A chat's work for another ends: that chat told, open and with its Arsenal on (`arsenalReportDone`).
        Chat.arsenalReportSend = { to, _, report in
            let id = to.uuidString
            guard AgentGrants.tier(chat: id) != .off, let sender = AgentReads.chatsByID()[id], sender.arsenal != nil else { return }
            sender.arsenalQueueReport(report)
        }
        // A report's sender after a relaunch: the open chat its key names.
        Chat.arsenalChat = { key in AgentReads.chatsByID().values.first { $0.arsenalSenderKey == key } }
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

    private func refuse(_ client: Client, _ code: AgentCode, _ message: String) {
        clients[client.token] = nil
        client.finish(after: Self.encode(AgentBye(code: code, message: message)))
        log("agent-refused", client, ["caller": client.callerClass, "chat": client.chat, "code": code.rawValue])
        if !client.follows.isEmpty || !client.waits.isEmpty { followsChanged() }
    }

    /// Writes a log line a caller caused, while its budget lasts: after that one line a minute
    /// says so, so a caller can't write the audit trail out of the log.
    private func log(_ event: String, _ client: Client, _ fields: KeyValuePairs<String, String?>) {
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

    private func tier(_ client: Client) -> AgentTier {
        client.chat.map { AgentGrants.tier(chat: $0) } ?? AgentGrants.external
    }

    private func callerInfo(_ client: Client) -> AgentCallerInfo {
        let chat = client.chat.flatMap { AgentReads.chatsByID()[$0] }
        return AgentCallerInfo(
            class: client.callerClass, chat: client.chat, short: client.chat.map(AgentReads.short), title: chat.map { AgentReads.title($0.title) })
    }

    // MARK: Commands

    private func command(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) {
        lastResult = "ok"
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
    private var lastResult = "ok"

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
            return chat.id.uuidString
        case AgentCommand.follow.name:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            follow(chat, id, args, client)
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
            done(chat.arsenalAnswer(card, args.answers ?? [], deny: args.deny ?? false, allow: args.allow ?? false, always: args.always ?? false, by: callerChat(client), tier: ArsenalTier(rawValue: tier(client).rawValue)), chat, client, id)
            return chat.id.uuidString
        default:
            fail(client, id, .unknownCommand, Self.message(.unknownCommand))
        }
        return nil
    }

    /// A chat closed as its tab's close closes it (`Workspace.arsenalClose`), named by its full or
    /// short id only (`AgentRefs.resolveID`): titles repeat, so a title names none, and the ids that
    /// hold it come back to pick from. Never the caller's own; one it drives.
    private func closeChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let ref = args.chat, !ref.isEmpty, ref.utf8.count <= 128 else {
            fail(client, id, .noChat, "Name the chat by its short id (kore ls) or its full id.")
            return nil
        }
        let chats = Dictionary(AgentReads.readable(own: client.chat).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) “\(AgentReads.title($0.title))”" }.joined(separator: ", ") }
        let chat: Chat
        switch AgentRefs.resolveID(ref, chats: chats.values.map { (id: $0.id.uuidString, title: $0.title) }) {
        case .chat(let found):
            guard let found = chats[found] else {
                fail(client, id, .noChat, "That chat isn't open in Kore.")
                return nil
            }
            chat = found
        case .itself:
            fail(client, id, .refused, "A chat never closes itself.")
            return nil
        case .none:
            fail(client, id, .noChat, "No open chat has the id \u{201C}\(ref)\u{201D}.")
            return nil
        case .byTitle(let ids):
            fail(client, id, .ambiguous, "Close takes an id, never a title: " + named(ids))
            return nil
        case .ambiguous(let ids):
            fail(client, id, .ambiguous, "Several chats have that short id: give the full one. " + named(ids))
            return nil
        }
        let chatId = chat.id.uuidString
        guard chatId != client.chat else {
            fail(client, id, .refused, "A chat never closes itself.")
            return chatId
        }
        guard drivable(chat, client, id, takesAway: true) != nil else { return chatId }
        guard let window = AgentReads.workspace(of: chat) else {
            fail(client, id, .noWindow, "That chat has no window.")
            return chatId
        }
        let short = AgentReads.short(chatId)
        switch window.arsenalClose(chat, closesWindow: windowRefusal(window, client) == nil) {
        case .failure(let refusal): fail(client, id, .refused, refusal.message)
        case .success(let said): send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: said, short: short)))
        }
        return chatId
    }

    // MARK: Windows

    /// Why this caller may not close `window` whole (the owner via Kore-main, for 0.3.12): never
    /// its own window or the last one; below Act device only one all of whose tabs it opened (none
    /// the user's or another chat's, or no tabs at all), and never a box's. Nil: it may, once
    /// nothing in it would be lost (`Workspace.arsenalCloseWindow`). A last tab's close and archive
    /// take the window with it on the same rule.
    private func windowRefusal(_ window: Workspace, _ client: Client) -> (code: AgentCode, message: String)? {
        let own = callerChat(client)
        if let kept = window.arsenalWindowKept(caller: own) { return (.refused, kept) }
        let tier = tier(client)
        if tier >= .device { return nil }
        if window.boxFolder != nil {
            return (.tier, "A box's window needs Arsenal's \(AgentTools.tierName("device")) tier; this chat has \(AgentTools.tierName(tier.rawValue)). " + AgentTools.howLine)
        }
        guard let own, window.arsenalOpenedAll(by: Workspace.openerKey(own)) else {
            return (.notOwn, "That window has tabs this chat didn't open: below \(AgentTools.tierName("device")), only a window all its own closes.")
        }
        return nil
    }

    /// `window.close`: a window named as `kore_list_chats` names it (its name, or its folder as
    /// listed, `device:path` for a box's), closed as its close button closes it once nothing in it
    /// would be lost (`windowRefusal` says who may). Logged with the window's folder.
    private func closeWindow(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let ref = args.window?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 256 else {
            fail(client, id, .invalid, "Name the window: its name or its folder, as kore_list_chats shows it.")
            return nil
        }
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "This chat closed.")
            return nil
        }
        var seen = Set<ObjectIdentifier>()
        let found = (AgentReads.workspaces().filter { AgentReads.named($0, ref) } + Self.windows(named: ref, from: home))
            .filter { !$0.isClosed && seen.insert(ObjectIdentifier($0)).inserted }
        let folder = { (window: Workspace) in window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path) }
        guard let window = found.first else {
            fail(client, id, .noWindow, "No Kore window is called \(ref.prefix(64)).")
            return nil
        }
        guard found.count == 1 else {
            fail(client, id, .ambiguous, "Several windows go by that name: give its folder. " + found.map(folder).joined(separator: ", "))
            return nil
        }
        let target = folder(window)
        if let refusal = windowRefusal(window, client) {
            fail(client, id, refusal.code, refusal.message)
            return target
        }
        switch window.arsenalCloseWindow() {
        case .failure(let refusal): fail(client, id, .refused, refusal.message)
        case .success(let said): send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: own.id.uuidString, message: said)))
        }
        return target
    }

    // MARK: Archive

    /// `chat.archive` / `chat.unarchive` (the owner via Kore-main, 2026-12-01), by id only, never a
    /// title. Archive: an open chat's tab closes as kore_close closes it, then History archives it;
    /// a past chat (this chat's window's History) is archived there. Unarchive: back in History, not
    /// opened. Act limited: this chat (once its turn ends; never the user's own) and the open tabs
    /// it opened, and puts back what it archived; Act unlimited: any chat at or below its mode, the
    /// user's own too. Another device's chat needs Act device.
    private func archiveChat(_ args: AgentArgs, _ client: Client, _ id: String, on: Bool) -> String? {
        guard let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref.utf8.count <= 128 else {
            fail(client, id, .noChat, "Name the chat by its id: its short id (kore ls), its full id, or a past chat's (kore history).")
            return nil
        }
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "This chat closed.")
            return nil
        }
        if on {
            let chats = Dictionary(AgentReads.readable(own: client.chat).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
            let named = { (ids: [String]) in ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) “\(AgentReads.title($0.title))”" }.joined(separator: ", ") }
            switch AgentRefs.resolveID(ref, chats: chats.values.map { (id: $0.id.uuidString, title: $0.title) }) {
            case .itself:
                return archiveOpen(own, own, client, id)
            case .chat(let found):
                guard let chat = chats[found] else { break }
                return archiveOpen(chat, own, client, id)
            case .byTitle(let ids):
                fail(client, id, .ambiguous, "Archive takes an id, never a title: " + named(ids))
                return nil
            case .ambiguous(let ids):
                fail(client, id, .ambiguous, "Several chats have that short id: give the full one. " + named(ids))
                return nil
            case .none:
                break
            }
        }
        // A past chat, by its History id.
        Task { @MainActor [weak self, weak client] in
            let found = await home.arsenalPast(ref)
            guard let self, let client, AgentChannel.current === self else { return }
            let session: SessionSummary
            switch found {
            case .failure(let refusal):
                return self.fail(client, id, .noChat, refusal.message)
            case .success(let summary):
                session = summary
            }
            if on, let chat = home.arsenalOpenChat(session: session.id) {
                _ = self.archiveOpen(chat, own, client, id)
                return
            }
            if self.tier(client) < .drive, on || !own.arsenalArchived.contains(session.id) {
                return self.fail(client, id, .notOwn, on ? Chat.archiveLimitedLine : Chat.unarchiveLimitedLine)
            }
            let result = on ? await home.arsenalArchive(past: session) : await home.arsenalUnarchive(session)
            guard AgentChannel.current === self else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let said):
                if on { own.arsenalKeepArchived(session.id) } else { own.arsenalArchived.removeAll { $0 == session.id } }
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: session.id, message: said, short: Workspace.shortID(session.id))))
            }
        }
        return nil
    }

    /// An open chat archived: the caller's own once its turn ends, one it opened at Act limited,
    /// any other it drives (no freer than it) at Act unlimited.
    private func archiveOpen(_ chat: Chat, _ own: Chat, _ client: Client, _ id: String) -> String? {
        let chatId = chat.id.uuidString
        // Itself: an agent opened it (else it's the user's); another: this chat opened it.
        let opened = chat === own ? own.isHelper : chat.isHelper(of: Workspace.openerKey(own))
        // The user's own chat (no agent opened it, or the user took it over), or one another chat opened.
        if !opened, tier(client) < .drive {
            fail(client, id, .notOwn, chat === own ? Chat.archiveOwnerLine : Chat.archiveLimitedLine)
            return chatId
        }
        if chat !== own, !opened, !chat.noFreer(than: own) {
            fail(client, id, .notOwn, chat.freerLine(than: own))
            return chatId
        }
        guard tier(client) >= .device || chat.boxPlace?.connection === own.boxPlace?.connection else {
            fail(client, id, .tier, "A chat on another device needs Arsenal's \(AgentTools.tierName("device")) tier; this chat has \(AgentTools.tierName(tier(client).rawValue)). " + AgentTools.howLine)
            return chatId
        }
        guard let window = AgentReads.workspace(of: chat), let session = window.arsenalSession(of: chat) else {
            fail(client, id, .refused, Chat.archiveNothingLine)
            return chatId
        }
        let short = AgentReads.short(chatId)
        if chat === own {
            // Nothing is archived while it works: this turn ends first.
            own.arsenalArchiveAtEnd = true
            own.arsenalKeepArchived(session.id)
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: Chat.archiveAtEndLine, short: short)))
            return chatId
        }
        let closes = windowRefusal(window, client) == nil
        Task { @MainActor [weak self, weak client] in
            let result = await window.arsenalArchive(chat, closesWindow: closes)
            guard let self, let client, AgentChannel.current === self else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let said):
                own.arsenalKeepArchived(session.id)
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: said, short: short)))
            }
        }
        return chatId
    }

    // MARK: Sending, and waking a chat

    /// `text` with the helper's ground rule in front (`HelperRule`) when it goes to a chat the
    /// caller opened (its opener); as it is to any other chat.
    private func ruled(_ text: String, to chat: Chat, _ client: Client) -> String {
        guard let own = callerChat(client), chat !== own, chat.isHelper(of: Workspace.openerKey(own)) else { return text }
        return HelperRule.applied(text)
    }

    /// `chat.send`: a message to a chat it drives, queued while that chat works. An open chat it
    /// names goes as it always went (`sendOpen`); with `folder`, only that folder's window's open
    /// chats are looked at. A name no open chat has is looked for in History: the chat is woken
    /// (`wake`), opened as `chat.open` opens it, then sent the message.
    private func sendChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        var scope: Workspace?
        if args.folder != nil {
            guard let window = window(args, client, id) else { return nil }
            scope = window
        }
        if let ref = args.chat, !ref.isEmpty, case .none = lookup(ref, client, in: scope).found {
            return wake(ref, args, client, id, in: scope)
        }
        guard let chat = other(args, client, id, in: scope) else { return nil }
        return sendOpen(chat, args, client, id)
    }

    /// A message to an open chat it drives, as the composer sends it.
    private func sendOpen(_ chat: Chat, _ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let text = args.text, text.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the message, \(Self.textMax / 1024) KiB at most.")
            return chat.id.uuidString
        }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            fail(client, id, .limit, "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
            return chat.id.uuidString
        }
        delivered(chat, text, lead: "", spend: true, named: false, reportTo: reportTo(args, client), when: Self.when(args), client, id)
        return chat.id.uuidString
    }

    /// Sends that wait for a chat being woken, by its window and History id: the first opens it,
    /// the rest go after it in the order they came, so one chat opens once and its messages keep
    /// their order however close together they arrive.
    private var waking: [WakeKey: [(Result<(chat: Chat, opened: Bool), ArsenalRefusal>) -> Void]] = [:]

    /// A woken chat's send is answered once: when its CLI has the message, or at the patience's end.
    @MainActor
    private final class WakeAnswer {
        var answered = false
        var patience: Task<Void, Never>?
    }

    /// Why a woken chat's message didn't go, as its caller is told.
    private struct WakeRefusal: Error {
        let code: AgentCode
        let text: String
    }

    private struct WakeKey: Hashable {
        let window: ObjectIdentifier
        let session: String
    }

    /// How long a woken chat's caller waits for its CLI to take the message before it's told the
    /// message waits there (the CLI's own start tries again for up to 17 s).
    package static var wakePatience: Duration = .seconds(40)

    /// A chat named by its CLI session id, or by a past chat History lists in the window (the
    /// caller's, or `folder`'s): opened as `chat.open` opens it (`Workspace.arsenalOpen`: its tab,
    /// its CLI's session resumed, its mode capped at the caller's, its Arsenal off), then sent the
    /// message as `sendOpen` sends it. The same tier, limits and reach as `chat.open` then
    /// `chat.send`: a new chat for the limits, and only a chat this caller could read and drive
    /// once it's open, so never one in another folder (opened, its Arsenal is off). Answered once
    /// its CLI has the message, or with why it doesn't.
    private func wake(_ ref: String, _ args: AgentArgs, _ client: Client, _ id: String, in scope: Workspace?) -> String? {
        let quoted = "\u{201C}\(ref.prefix(80))\u{201D}"
        // A caller outside Kore's chats has no window, so no History: as before.
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noChat, "No open chat matches \(quoted).")
            return nil
        }
        let window = scope ?? home
        let place = window.boxFolder ?? LinkSnapshot.homeRelative(window.folder.path)
        // An open chat named by its CLI session id, as kore history and kore show give it.
        let wanted = ref.trimmingCharacters(in: .whitespaces).lowercased()
        let readable = AgentReads.readable(own: client.chat).filter { scope == nil || AgentReads.workspace(of: $0) === scope }
        let bySession = readable.filter { chat in
            guard let session = chat.listedId?.lowercased() else { return false }
            return ShortID.names(wanted, session)
        }
        if bySession.count == 1 {
            guard let chat = otherThan(client, bySession[0], id) else { return bySession[0].id.uuidString }
            return sendOpen(chat, args, client, id)
        }
        if bySession.count > 1 {
            let names = bySession.map { "\(AgentReads.short($0.id.uuidString)) \u{201C}\(AgentReads.title($0.title))\u{201D}" }
            fail(client, id, .ambiguous, "Several open chats' sessions start with \(quoted): " + names.joined(separator: ", ") + ".")
            return nil
        }
        // What `sendOpen` and `chat.open` check, before anything opens.
        guard let text = args.text, text.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the message, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        if let refusal = Chat.arsenalRefusal(text) {
            fail(client, id, .refused, refusal.message)
            return nil
        }
        if Chat.arsenalLead(text) == "/" {
            fail(client, id, .refused, "\(quoted) isn't open, and a \u{201C}/\u{201D} command goes only to an open chat, whose list has it: open it first (kore open).")
            return nil
        }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            fail(client, id, .limit, "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        // History is read (a box's over its link), one wake's lookup after another in a window, so
        // sends to a chat it's opening line up in the order they came. Answered once the chat is
        // open and has the message.
        let lookups = ObjectIdentifier(window)
        let previous = wakeLookups[lookups]
        let token = UUID()
        let lookup = Task { @MainActor [weak self, weak client] in
            await previous?.task.value
            defer { if self?.wakeLookups[lookups]?.token == token { self?.wakeLookups[lookups] = nil } }
            var past = await window.arsenalPast(fresh: false)
            var found = AgentRefs.resolvePast(ref, sessions: past.map { (id: $0.id, title: $0.title, archived: $0.archived) })
            // A list read before the chat closed may not have it yet: read once more before saying so.
            if case .none = found {
                past = await window.arsenalPast(fresh: true)
                found = AgentRefs.resolvePast(ref, sessions: past.map { (id: $0.id, title: $0.title, archived: $0.archived) })
            }
            guard let self, let client, AgentChannel.current === self, self.tier(client) >= .drive else { return }
            let summary: SessionSummary
            switch found {
            case .none:
                return self.fail(client, id, .noChat, "No open or past chat matches \(quoted) in \(place).")
            case .ambiguous(let ids):
                let byId = Dictionary(past.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let names = ids.compactMap { byId[$0] }.map { "\(AgentRefs.short($0.id)) \u{201C}\(AgentReads.title($0.title))\u{201D}" }
                return self.fail(client, id, .ambiguous, "Several past chats match \(quoted): " + names.joined(separator: ", ") + ". Name one by its id; nothing was sent.")
            case .session(let session):
                guard let found = past.first(where: { $0.id == session }) else { return self.fail(client, id, .noChat, "No open or past chat matches \(quoted) in \(place).") }
                summary = found
            }
            let title = "\u{201C}\(AgentReads.title(summary.title))\u{201D}"
            // Opened, its Arsenal is off: only a chat in the caller's own folder is one it reads then.
            guard window.folder.standardizedFileURL.path == home.folder.standardizedFileURL.path else {
                return self.fail(
                    client, id, .notOwn,
                    "\(title) is in History in \(place), another folder: opened from here its Arsenal is off, so this chat couldn't reach it. Nothing was opened or sent.")
            }
            self.wakeAndSend(summary, in: window, text: text, quiet: args.silent == true, report: args.report != false, when: Self.when(args), client, id)
        }
        wakeLookups[lookups] = (token, lookup)
        return nil
    }

    /// Each window's last wake lookup: the next waits for it.
    private var wakeLookups: [ObjectIdentifier: (token: UUID, task: Task<Void, Never>)] = [:]

    /// Opens the past chat (once, however many sends wait for it) and sends it this caller's message.
    private func wakeAndSend(
        _ summary: SessionSummary, in window: Workspace, text: String, quiet: Bool, report: Bool, when: SendWhen, _ client: Client, _ id: String
    ) {
        let key = WakeKey(window: ObjectIdentifier(window), session: summary.id)
        let first = waking[key] == nil
        guard let own = callerChat(client) else { return fail(client, id, .noWindow, "This chat closed.") }
        waking[key, default: []].append { [weak self, weak client] result in
            guard let self, let client, AgentChannel.current === self, self.tier(client) >= .drive else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let (chat, opened)):
                if opened && first { self.spentNew(chat, client) }
                self.sendWoken(chat, opened: opened && first, text: text, report: report, when: when, client, id)
            }
        }
        guard first else { return }
        Task { @MainActor [weak self] in
            let result = await window.arsenalOpen(session: summary.id, under: own, quiet: quiet)
            guard let self else { return }
            // Every send that waited, in the order they came: each message is in the chat before the next.
            for send in self.waking.removeValue(forKey: key) ?? [] { send(result) }
        }
    }

    /// The woken chat's message, under `chat.send`'s rules for this caller now (its reach, its
    /// limit), answered when the CLI has it: a CLI that didn't start says why (`delivered`).
    private func sendWoken(_ chat: Chat, opened: Bool, text: String, report: Bool, when: SendWhen, _ client: Client, _ id: String) {
        let title = "\u{201C}\(AgentReads.title(chat.title))\u{201D}"
        let lead = opened ? "Opened \(title). " : ""
        // Opened, it must be one this caller reads and drives, as `chat.send` would find it.
        guard AgentReads.readable(own: client.chat).contains(where: { $0 === chat }) else {
            return fail(client, id, .notOwn, lead + "This chat can't reach it now: not sent.")
        }
        guard otherThan(client, chat, id) != nil else { return }
        if let free = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].nextFree() {
            return fail(client, id, .limit, lead + "\(Self.sendsPerMinute) messages a minute at most: " + Self.freesUp(free))
        }
        // Woken by this caller: its tab, beside it, as one it opened.
        if opened { _ = placed(chat, opened: true, AgentArgs(), client) }
        delivered(chat, text, lead: lead, spend: true, reportTo: report ? callerChat(client)?.id : nil, when: when, client, id)
    }

    /// `chat.send`'s and `chat.ask`'s `when`: queue (Kore holds it until that chat's work ends),
    /// unless the agent says now (the owner via Kore-main, 2026-12-03).
    static func when(_ args: AgentArgs) -> SendWhen { SendWhen.of(args.when, else: .queue) }

    /// `text` sent to `chat` as the composer sends it, answered once its CLI has it, or with why
    /// it didn't go (a CLI that couldn't start: its refusal, the message never left in the chat's
    /// composer), or at `wakePatience` that it's still starting. `spend`: a taken one counts
    /// against the caller's sends a minute.
    /// `named`: the answer carries the chat's short id (a chat it opened or woke; not one that was open).
    /// `reportTo`: the chat told once this one's work on it ends (`arsenalReportDone`).
    /// `early`: a CLI not up yet doesn't hold the answer; it says the message goes once it is (the
    /// chat works from the send on, so `chat.wait` waits for its turn).
    private func delivered(
        _ chat: Chat, _ text: String, lead: String, spend: Bool, opened: Bool = false, named: Bool = true, early: Bool = false, reportTo: UUID?,
        when: SendWhen = .now, _ client: Client, _ id: String
    ) {
        let text = ruled(text, to: chat, client)
        let chatId = chat.id.uuidString
        let short = AgentReads.short(chatId)
        let queued = chat.status.isRunning
        // Kore holds it (`Chat.queueSend`): answered at once.
        let held = when == .queue && !chat.queueGoesNow
        let once = WakeAnswer()
        let answer: @MainActor (Result<String, WakeRefusal>) -> Void = { [weak self, weak client] outcome in
            guard !once.answered else { return }
            once.answered = true
            once.patience?.cancel()
            guard let self, let client else { return }
            switch outcome {
            case .success(let said):
                if spend { self.callerChat(client)?.arsenalDid(.message) }
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: lead + said, short: named ? short : nil)))
            case .failure(let refusal):
                // A chat it just opened stays open: its id, to close it.
                self.fail(client, id, refusal.code, lead + refusal.text + (opened && refusal.code != .noChat ? " It's open as \(short) (kore_close closes it)." : ""))
            }
        }
        let outcome = chat.arsenalSend(text, from: callerName(client), sender: callerSender(client), reportTo: reportTo, when: when) { taken in
            switch taken {
            case .success: answer(.success(held ? Chat.heldLine : queued ? "Sent into its running turn: its CLI takes it as that turn allows." : "Sent."))
            case .failure(let error):
                if AgentReads.chatsByID()[chatId] == nil {
                    answer(.failure(WakeRefusal(code: .noChat, text: "It closed before its CLI took the message: not sent.")))
                } else {
                    answer(.failure(WakeRefusal(code: .refused, text: "Not sent: \(chat.provider.name) couldn't take it (\(Chat.reason(error))).")))
                }
            }
        }
        switch outcome {
        case .failure(let refusal):
            answer(.failure(WakeRefusal(code: .refused, text: refusal.message)))
        case .success:
            // Spent only by a message the chat takes.
            if spend { _ = sendBudgets[client.key, default: RateLimiter(limit: Self.sendsPerMinute, per: 60)].take() }
            guard !once.answered else { return }
            if early {
                answer(.success("Its CLI is starting: the message goes once it's up (kore_wait \(short) waits for it)."))
                return
            }
            once.patience = Task { @MainActor in
                try? await Task.sleep(for: Self.wakePatience)
                guard !Task.isCancelled else { return }
                answer(.success("Its CLI is still starting: the message goes once it has (kore log \(short) shows it)."))
            }
        }
    }

    // MARK: Chat to chat

    /// Why a chat named for an ask names none.
    private struct RefWhy: Error {
        let text: String
        init(_ text: String) { self.text = text }
    }

    /// A chat named by its id only, as close names one; why not (for "Not asked: ") otherwise.
    private func byID(_ ref: String?, _ client: Client) -> Result<Chat, RefWhy> {
        guard let ref, !ref.isEmpty, ref.utf8.count <= 128 else { return .failure(RefWhy("name the chat by its short id (kore ls) or its full id")) }
        let chats = Dictionary(AgentReads.readable(own: client.chat).map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let named = { (ids: [String]) in ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) “\(AgentReads.title($0.title))”" }.joined(separator: ", ") }
        switch AgentRefs.resolveID(ref, chats: chats.values.map { (id: $0.id.uuidString, title: $0.title) }) {
        case .chat(let found): return chats[found].map(Result.success) ?? .failure(RefWhy("\(ref) is closed"))
        case .itself: return .failure(RefWhy("a chat doesn't ask itself"))
        case .none: return .failure(RefWhy("\(ref.prefix(40)) is closed"))
        case .byTitle(let ids): return .failure(RefWhy("ask takes an id, never a title: " + named(ids)))
        case .ambiguous(let ids): return .failure(RefWhy("several chats have that short id, give the full one: " + named(ids)))
        }
    }

    /// A refusal the asker's chat shows as a line, in the same words the agent reads.
    private func refuseLine(_ chat: Chat?, _ client: Client, _ id: String, _ what: String, _ why: String) {
        let text = "Not \(what): \(why)"
        chat?.note("⊘ " + text)
        fail(client, id, .refused, text)
    }

    /// `chat.ask`: a question to another Act unlimited chat, by its id, sent once it's idle
    /// (`ArsenalAsks`). Answers with the ask's id at once; the answer comes to `chat.wait`. A box's
    /// chat asks a Mac's as a Mac's asks a box's (the owner, 2026-11-19): a message, as `chat.send`
    /// sends one; only a fetch from another device needs Act device.
    private func askChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let asker = callerChat(client) else {
            fail(client, id, .noWindow, "Only a chat in Kore asks another.")
            return nil
        }
        guard let question = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !question.isEmpty, question.utf8.count <= Self.textMax else {
            fail(client, id, .invalid, "Say the question, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        let target: Chat
        switch byID(args.chat, client) {
        case .failure(let why):
            refuseLine(asker, client, id, "asked", why.text)
            return nil
        case .success(let chat): target = chat
        }
        let targetId = target.id.uuidString
        let name = AgentReads.title(target.title)
        if target === asker {
            refuseLine(asker, client, id, "asked", "a chat doesn't ask itself")
            return targetId
        }
        guard target.noFreer(than: asker) else {
            let always = target.alwaysAllowed && !asker.alwaysAllowed
            refuseLine(asker, client, id, "asked", always ? "\(name) was told Always allow and this chat wasn't" : "\(name)'s mode lets it do more on its own than this chat's")
            return targetId
        }
        let shared = ArsenalAsks.shared
        if let why = shared.askRefusal(asker: asker.id.uuidString, target: targetId, targetName: name, targetTier: AgentGrants.tier(chat: targetId)) {
            refuseLine(asker, client, id, "asked", why)
            return targetId
        }
        // A chat it opened reads the helper's ground rule first.
        let now = Self.when(args) == .now
        let ask = shared.ask(asker, target, question: question, rule: target.isHelper(of: Workspace.openerKey(asker)), now: now)
        send(client, AgentResult(id: id, ok: true, data: AgentAskSent(
            chat: targetId, ask: ask.id,
            message: "Asked “\(name)” (ask \(ask.id)): " + (now ? "it goes to it now." : "it goes as its next message once its work ends.") + " The answer comes to kore_wait with ask \(ask.id), and as a line in this chat; an ask ends after \(Int(ArsenalAsks.lifetime / 60)) min.")))
        return targetId
    }

    /// `chat.reply`: the answer to an ask this chat was asked, with a file from its own folder if
    /// given (fetch's rules), into the asker's inbox.
    private func replyAsk(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let replier = callerChat(client), let home = AgentReads.workspace(of: replier) else {
            fail(client, id, .noWindow, "Only a chat in Kore answers an ask.")
            return nil
        }
        guard let askId = args.ask?.trimmingCharacters(in: .whitespaces).lowercased(), !askId.isEmpty,
            let text = args.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty, text.utf8.count <= Self.textMax
        else {
            fail(client, id, .invalid, "Name the ask and say the answer, \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        let shared = ArsenalAsks.shared
        if let why = shared.replyRefusal(askId, from: replier.id.uuidString) {
            refuseLine(replier, client, id, "answered", why)
            return nil
        }
        guard let ask = shared.asks[askId] else { return nil }
        guard let path = args.path, !path.isEmpty else {
            if let done = shared.answer(askId, text: text, file: nil) {
                shared.answered(done)
                AgentReads.chatsByID()[ask.asker]?.arsenalReportTo = replier.id
            }
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: ask.asker, message: "Answered “\(ask.askerName)”.")))
            return ask.asker
        }
        guard let asker = AgentReads.chatsByID()[ask.asker], let window = AgentReads.workspace(of: asker) else {
            refuseLine(replier, client, id, "answered", "\(ask.askerName) is closed")
            return ask.asker
        }
        if let why = shared.fetchRefusal(replier.id.uuidString) {
            refuseLine(replier, client, id, "answered", why)
            return ask.asker
        }
        let own = home.arsenalPlace
        let source: FilePlace
        switch ArsenalFetch.place(path, base: own, names: Workspace.arsenalBoxNames()) {
        case .failure(let refusal):
            refuseLine(replier, client, id, "answered", refusal.line)
            return ask.asker
        case .success(let place): source = place
        }
        let inbox = window.arsenalInbox
        let held = Workspace.arsenalBoxes(Set([source.alias, inbox.alias].compactMap { $0 }))
        Task { @MainActor [weak self, weak client] in
            // Its own folder only, on its own device.
            let roots = source.alias == own.alias ? [own.path] : []
            let result = await ArsenalFetch.run(source, roots: roots, into: inbox, boxes: held.boxes, acrossDevices: true)
            held.release()
            guard let self, let client else { return }
            switch result {
            case .failure(let refusal):
                self.refuseLine(replier, client, id, "answered", refusal.line)
            case .success(let landed):
                shared.spentFetch(replier.id.uuidString)
                guard let done = shared.answer(askId, text: text, file: landed.path) else {
                    return self.refuseLine(replier, client, id, "answered", shared.replyRefusal(askId, from: replier.id.uuidString) ?? "that ask ended")
                }
                shared.answered(done, file: .init(name: landed.name, where: ArsenalFetch.inbox + "/" + landed.name))
                AgentReads.chatsByID()[ask.asker]?.arsenalReportTo = replier.id
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: ask.asker, message: "Answered “\(ask.askerName)”, with \(landed.name).")))
            }
        }
        return ask.asker
    }

    /// `file.fetch`: one file from a folder a Kore window has open, on this Mac or a box, into
    /// this chat's `.kore/inbox/` (`ArsenalFetch`); from another device than the chat's, at Act
    /// device only.
    private func fetchFile(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let asker = callerChat(client), let window = AgentReads.workspace(of: asker) else {
            fail(client, id, .noWindow, "Only a chat in Kore fetches, into its own folder.")
            return nil
        }
        guard let path = args.path, !path.isEmpty, path.utf8.count <= 4096 else {
            fail(client, id, .invalid, "Name the file: device:path, or a path on this chat's device.")
            return nil
        }
        let shared = ArsenalAsks.shared
        if let why = shared.fetchRefusal(asker.id.uuidString) {
            refuseLine(asker, client, id, "fetched", why)
            return nil
        }
        let inbox = window.arsenalInbox
        let source: FilePlace
        switch ArsenalFetch.place(path, base: window.arsenalPlace, names: Workspace.arsenalBoxNames()) {
        case .failure(let refusal):
            refuseLine(asker, client, id, "fetched", refusal.line)
            return nil
        case .success(let place): source = Workspace.arsenalAbsolute(place)
        }
        let held = Workspace.arsenalBoxes(Set([source.alias, inbox.alias].compactMap { $0 }))
        let roots = Workspace.arsenalRoots(on: source.alias)
        let across = tier(client) >= .device
        Task { @MainActor [weak self, weak client] in
            let result = await ArsenalFetch.run(source, roots: roots, into: inbox, boxes: held.boxes, acrossDevices: across)
            held.release()
            guard let self, let client else { return }
            switch result {
            case .failure(let refusal):
                self.refuseLine(asker, client, id, "fetched", refusal.line)
            case .success(let landed):
                shared.spentFetch(asker.id.uuidString)
                let line = "Fetched \(source.name) from \(source.device) → \(ArsenalFetch.inbox)/\(landed.name)"
                asker.note("↓ " + line)
                self.send(client, AgentResult(id: id, ok: true, data: AgentFetched(file: landed.path, message: line + ".")))
            }
        }
        return nil
    }

    /// `chat.wait` on an ask this chat made: its answer once it comes (or `timeout`), or how it ended.
    private func waitAsk(_ askId: String, _ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        let askId = askId.trimmingCharacters(in: .whitespaces).lowercased()
        guard let ask = ArsenalAsks.shared.asks[askId], ask.asker == client.chat else {
            fail(client, id, .noChat, "This chat made no ask with that id.")
            return nil
        }
        final class Once { var sent = false }
        let once = Once()
        let reply = { [weak self, weak client] (ask: ArsenalAsks.Ask, timedOut: Bool) in
            guard let self, let client, !once.sent else { return }
            once.sent = true
            let state = switch ask.ended {
            case .answered: "answered"
            case .expired: "expired"
            case .gone: "gone"
            case .cancelled: "cancelled"
            case nil: "waiting"
            }
            self.send(client, AgentResult(id: id, ok: true, data: AgentAskWaited(ask: ask.id, state: state, answer: ask.answer, file: ask.file, timedOut: timedOut)))
        }
        ArsenalAsks.shared.whenEnded(askId) { reply($0, false) }
        guard !once.sent else { return ask.target }
        let seconds = min(max(args.timeout ?? Self.waitMax, 1), Self.waitMax)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) {
            MainActor.assumeIsolated {
                if let now = ArsenalAsks.shared.asks[askId] { reply(now, true) }
            }
        }
        return ask.target
    }

    /// The caller's own chat, when it's one of Kore's.
    private func callerChat(_ client: Client) -> Chat? { client.chat.flatMap { AgentReads.chatsByID()[$0] } }

    /// The longest message a caller may send.
    static let textMax = ArsenalRules.textMax

    /// The chat a change names (`.` when none is named): the caller's own, or with Drive one it may drive.
    private func changeable(_ args: AgentArgs, _ client: Client, _ id: String, takesAway: Bool = false) -> Chat? {
        guard let chat = resolve(args.chat ?? ".", client, id) else { return nil }
        if chat.id.uuidString == client.chat { return chat }
        return drivable(chat, client, id, takesAway: takesAway)
    }

    /// A chat other than the caller's own, that it may drive: a message, a stop or an answer to
    /// itself would come from inside its own turn.
    private func other(_ args: AgentArgs, _ client: Client, _ id: String, in scope: Workspace? = nil, takesAway: Bool = false) -> Chat? {
        guard let chat = resolve(args.chat, client, id, in: scope) else { return nil }
        return otherThan(client, chat, id, takesAway: takesAway)
    }

    /// `chat` when it isn't the caller's own and the caller drives it (`other`'s checks).
    private func otherThan(_ client: Client, _ chat: Chat, _ id: String, takesAway: Bool = false) -> Chat? {
        guard chat.id.uuidString != client.chat else {
            fail(client, id, .refused, "Not this chat: it's the one asking.")
            return nil
        }
        return drivable(chat, client, id, takesAway: takesAway)
    }

    /// Act unlimited (`drive`) reaches any chat it can read whose mode is at or below its own (the
    /// owner's rule, 2026-11-08: "any chat at its level"). What it can read is Read's (`watch`) limit.
    /// `takesAway`: a stop, a close or a lower mode only takes power away, so it reaches a chat
    /// freer than the caller too (the owner, 2026-11-28).
    private func drivable(_ chat: Chat, _ client: Client, _ id: String, takesAway: Bool = false) -> Chat? {
        guard tier(client) >= .drive, let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }) else {
            fail(client, id, .notOwn, "Act limited changes only this chat.")
            return nil
        }
        guard takesAway || chat.noFreer(than: own) else {
            fail(client, id, .notOwn, chat.freerLine(than: own))
            return nil
        }
        return chat
    }

    /// The chat a reminder is for: the caller's own (any tier), another it drives (Act unlimited,
    /// at or below its mode), and one on another device than the caller's (a box's chat for a Mac's,
    /// the Mac's or another box's for a box's) with Act device (the owner via Kore-main, 2026-11-30).
    private func remindable(_ args: AgentArgs, _ client: Client, _ id: String) -> Chat? {
        guard let chat = resolve(args.chat ?? ".", client, id) else { return nil }
        if chat.id.uuidString == client.chat { return chat }
        guard tier(client) >= .drive else {
            fail(client, id, .tier, "Another chat's reminder needs Arsenal's \(AgentTools.tierName("drive")) tier; this chat has \(AgentTools.tierName(tier(client).rawValue)). " + AgentTools.howLine)
            return nil
        }
        guard let chat = drivable(chat, client, id), let own = callerChat(client) else { return nil }
        guard tier(client) >= .device || chat.boxPlace?.connection === own.boxPlace?.connection else {
            fail(client, id, .tier, "A chat on another device needs Arsenal's \(AgentTools.tierName("device")) tier; this chat has \(AgentTools.tierName(tier(client).rawValue)). " + AgentTools.howLine)
            return nil
        }
        return chat
    }

    /// The chat a message's sender is, to be told once the work it sent ends; none with `report: false`.
    private func reportTo(_ args: AgentArgs, _ client: Client) -> UUID? {
        args.report == false ? nil : callerChat(client)?.id
    }

    /// The caller as the receiving chat names it: its title in quotes, and its short id, which
    /// no title can be or fake ("sent by you" can't be made).
    private func callerName(_ client: Client) -> String {
        guard let chat = client.chat, let own = AgentReads.chatsByID()[chat] else { return "an agent" }
        let title = AgentReads.title(own.title).filter { !"“”\"\n\r".contains($0) }.prefix(60)
        return "“\(title)” · \(AgentReads.short(chat))"
    }

    /// The caller as a message's sender (its tag in the receiving chat); nil outside Kore.
    private func callerSender(_ client: Client) -> MessageSender? {
        guard let chat = client.chat, let own = AgentReads.chatsByID()[chat] else { return nil }
        var sender = own.asSender
        sender.name = Chat.senderName(AgentReads.title(own.title))
        return sender
    }

    /// A new chat in the caller's window, in front, at or below its mode; its first message, if given.
    /// A chat on a box opens it on that box, or with `place` `mac` in a window on this Mac; with
    /// `folder` (Act device), in that folder's window. `silent`: the tab in front stays.
    private func newChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Only a chat in Kore opens chats, in its own window.")
            return nil
        }
        if let folder = args.folder { return newChat(in: folder, args, from: home, client, id) }
        let window: Workspace
        switch args.place {
        case nil, "box": window = home
        case "mac":
            guard let mac = home.macWindow else {
                fail(client, id, .noWindow, "No Kore window is open on the Mac.")
                return nil
            }
            window = mac
        default:
            fail(client, id, .invalid, "place is box or mac.")
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        if let text = args.text, text.utf8.count > Self.textMax {
            fail(client, id, .invalid, "A message can be \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        switch window.arsenalNewChat(provider: args.provider ?? own.provider.id, model: args.model, mode: args.mode, under: own, quiet: args.silent == true) {
        case .failure(let refusal):
            fail(client, id, .refused, refusal.message)
            return nil
        case .success(let chat):
            return made(chat, "Opened a \(chat.provider.name) chat.", args, client, id)
        }
    }

    /// A new chat's answer: counted, its first message sent, its short id back. A chat no open
    /// window of Kore's has (one made in a window Kore no longer lists) is refused, not answered
    /// with an id nothing finds. `early`: answered once the chat exists, its first message going
    /// once its CLI is up (`chat.wait` waits for it), not after the CLI's start.
    private func made(_ chat: Chat, _ lead: String, _ args: AgentArgs, _ client: Client, _ id: String, early: Bool = false) -> String {
        let chatId = chat.id.uuidString
        guard AgentReads.workspace(of: chat) != nil else {
            log("arsenal-new-unlisted", client, ["caller": client.callerClass, "chat": client.chat, "target": chatId])
            fail(client, id, .noWindow, "Kore made the chat, but its window isn't one Kore lists as open: ask again in a moment.")
            return chatId
        }
        spentNew(chat, client)
        let message = lead + placed(chat, opened: true, args, client)
        // Its first message: answered once its CLI has it, or with why not (a box that won't
        // start it), never "Sent." before it went.
        if let text = args.text, !text.isEmpty {
            delivered(chat, text, lead: message + " ", spend: false, opened: true, early: early, reportTo: reportTo(args, client), client, id)
            return chatId
        }
        send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: message, short: AgentReads.short(chatId))))
        return chatId
    }

    /// A tab an agent opened (`opened`; else one that was open already): its opener and the turn
    /// it was opened in kept with it; placed where `to` says, or beside the caller
    /// (`Workspace.arsenalSettle`); then in the group it named (`group`). What its answer adds.
    private func placed(_ chat: Chat, opened: Bool, _ args: AgentArgs, _ client: Client) -> String {
        guard let own = callerChat(client), let window = AgentReads.workspace(of: chat) else { return "" }
        var said = ""
        if opened, own !== chat {
            chat.opener = ArsenalOpener(by: Workspace.openerKey(own), turn: own.arsenalTurn)
            if let refusal = window.arsenalSettle(chat, to: args.to, by: own) { said += " " + refusal }
        } else if args.to != nil {
            said += " It was open: it stays where it is (kore_arrange moves it)."
        }
        guard let group = args.group else { return said }
        switch window.arsenalJoin(chat, group: group, by: own, front: args.silent != true) {
        case .success(let line): return said + " " + line
        case .failure(let refusal): return said + " " + refusal.message
        }
    }

    /// The caller's window's tabs and groups arranged (`Workspace.arsenalArrange`): layout only,
    /// in its own window; a tab another window has is refused with that reason.
    private func arrangeTabs(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let own = callerChat(client), let home = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Only a chat in Kore arranges tabs, in its own window.")
            return nil
        }
        let tabs = args.tabs ?? []
        guard tabs.allSatisfy({ $0.utf8.count <= 64 }), [args.group, args.to, args.name].allSatisfy({ ($0 ?? "").utf8.count <= 256 }) else {
            fail(client, id, .invalid, "Tab ids, group names and places are short.")
            return own.id.uuidString
        }
        // Showing brings a window forward: kore_show_tab's job, and its tier.
        if args.show == true, tier(client) < .drive {
            fail(client, id, .tier, AgentChannel.message(.tier))
            return own.id.uuidString
        }
        let ask = ArsenalArrange(
            tabs: tabs, group: args.group, to: args.to, fold: args.fold, name: args.name, ungroup: args.ungroup ?? false, show: args.show ?? false,
            asked: args.asked ?? false)
        let others = AgentReads.workspaces().filter { $0 !== home }
        done(home.arsenalArrange(ask, by: own, elsewhere: { ref in others.contains { $0.arsenalTab(ref) != nil } }), own, client, id)
        return own.id.uuidString
    }

    /// The lowest tier that opens a chat in another folder's window (the owner, 2026-11-22).
    static let folderTier = AgentTier.device

    /// `chat.new` with `folder`: that folder's window (a path on the caller's device, or
    /// `device:path` on a connected box Kore has), opened when none is, quietly with `silent`;
    /// the chat as `arsenalNewChat` makes one, under the same limits.
    private func newChat(in folder: String, _ args: AgentArgs, from home: Workspace, _ client: Client, _ id: String) -> String? {
        let has = tier(client)
        guard has >= Self.folderTier else {
            fail(client, id, .tier, AgentTools.folderTierLine(has: has.rawValue))
            return nil
        }
        guard args.place == nil else {
            fail(client, id, .invalid, "Give folder or place, not both.")
            return nil
        }
        guard !folder.trimmingCharacters(in: .whitespaces).isEmpty, folder.utf8.count <= 4096 else {
            fail(client, id, .invalid, "Name the folder: a path, or device:path.")
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        if let text = args.text, text.utf8.count > Self.textMax {
            fail(client, id, .invalid, "A message can be \(Self.textMax / 1024) KiB at most.")
            return nil
        }
        let quiet = args.silent == true
        let clock = ContinuousClock()
        let start = clock.now
        // The caller held until it's answered: a chat made after it went is still made and kept,
        // and the outcome logged either way (`agent-cmd-done`).
        Task { @MainActor [weak self] in
            var times = ArsenalWindows.Times()
            let found = await ArsenalWindows.window(folder, from: home, quiet: quiet, times: &times)
            guard let self else { return }
            let gone = AgentChannel.current !== self || self.clients[client.token] == nil
            let chatStart = clock.now
            self.lastResult = "ok"
            var made: Chat?
            switch found {
            case .failure(let refusal):
                self.fail(client, id, .noWindow, refusal.message)
            case .success(let found):
                made = self.newChat(in: found.window, opened: found.opened, args, from: home, client, id)
            }
            let ms = { (d: Duration?) in d.map { String(Int(($0 / .milliseconds(1)).rounded())) } }
            let windowResult = switch found {
            case .failure: "failed"
            case .success(let found): found.opened ? "opened" : "found"
            }
            self.log("arsenal-window", client, [
                "kind": times.box ? "box" : "mac", "result": windowResult, "dial_ms": ms(times.dial), "window_ms": ms(times.window),
                "chat_ms": made == nil ? nil : ms(clock.now - chatStart),
            ])
            self.log("agent-cmd-done", client, [
                "caller": client.callerClass, "chat": client.chat, "cmd": AgentCommand.new.name, "target": made?.id.uuidString,
                "result": gone ? "caller-gone" : self.lastResult, "ms": ms(clock.now - start),
            ])
        }
        // Its log line names no chat and says no outcome: neither is known yet.
        lastResult = "pending"
        return nil
    }

    /// `chat.new` with `folder`, once its window is found or opened: the chat made there, under the
    /// caller's access and limits as they are now; nil when it wasn't (the caller told why).
    private func newChat(in window: Workspace, opened: Bool, _ args: AgentArgs, from home: Workspace, _ client: Client, _ id: String) -> Chat? {
        let quiet = args.silent == true
        // Its access and the limits again, after the wait for the window.
        guard AgentChannel.current === self, tier(client) >= Self.folderTier else {
            fail(client, id, .tier, AgentTools.folderTierLine(has: tier(client).rawValue))
            return nil
        }
        guard let own = callerChat(client) else {
            fail(client, id, .noWindow, "The chat that asked for it closed.")
            return nil
        }
        guard roomForNew(client, id) else { return nil }
        switch window.arsenalNewChat(provider: args.provider ?? own.provider.id, model: args.model, mode: args.mode, under: own, quiet: quiet) {
        case .failure(let refusal):
            fail(client, id, .refused, refusal.message)
            return nil
        case .success(let chat):
            // A window open already comes to the front, as its chat does; a quiet one stays.
            if !quiet, !opened, window !== home { ArsenalWindows.front(window) }
            let lead = "Opened a \(chat.provider.name) chat in \(window.windowName) (\(Self.startsWith(chat)))."
            _ = made(chat, lead, args, client, id, early: true)
            return chat
        }
    }

    /// The model and mode a chat it opened starts in, for its answer: "model haiku, mode Auto".
    static func startsWith(_ chat: Chat) -> String {
        let model = chat.controls.currentModel?.name ?? chat.launchModel ?? "\(chat.provider.name)'s default"
        let mode = chat.provider.modes.first { $0.id == chat.controls.mode }?.label ?? chat.controls.mode
        return "model \(model), mode \(mode)"
    }

    /// Room for a chat it makes: fewer than `madeOpen` of them open, and `newPerHour` not spent.
    /// Only a chat that opens spends it (`spentNew`).
    private func roomForNew(_ client: Client, _ id: String) -> Bool {
        let open = AgentReads.chatsByID()
        let mine = made[client.key]?.allObjects.filter { open[$0.id.uuidString] != nil } ?? []
        guard mine.count < Self.madeOpen else {
            fail(client, id, .limit, "\(Self.madeOpen) chats this one opened are open: close one first.")
            return false
        }
        if let free = newBudgets[client.key, default: RateLimiter(limit: Self.newPerHour, per: 3600)].nextFree() {
            fail(client, id, .limit, "\(Self.newPerHour) new chats an hour at most: " + Self.freesUp(free))
            return false
        }
        return true
    }

    private func spentNew(_ chat: Chat, _ client: Client) {
        // Made by this chat (and so by whatever made it): it never allows commands there.
        if let own = callerChat(client), own !== chat { chat.arsenalOrigins = Chat.origins(madeBy: own) }
        _ = newBudgets[client.key, default: RateLimiter(limit: Self.newPerHour, per: 3600)].take()
        let mine = made[client.key, default: .weakObjects()]
        made[client.key] = mine
        mine.add(chat)
    }

    /// When the next one frees up, for a limit's refusal.
    static func freesUp(_ date: Date, now: Date = Date()) -> String { ArsenalRules.freesUp(date, now: now) }

    /// A fork of a chat it reaches (its own included), opened as the fork in a message's menu opens
    /// one: in front, the conversation with it, in that chat's mode, Arsenal off. A new chat for the
    /// limits. Where it starts is the CLI's to say, so it answers when the tab is open.
    private func forkChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let chat = changeable(args, client, id) else { return nil }
        guard AgentReads.workspace(of: chat) != nil else {
            fail(client, id, .noChat, "That chat has no window of its own (it's on a board).")
            return chat.id.uuidString
        }
        guard roomForNew(client, id) else { return chat.id.uuidString }
        if let text = args.text, text.utf8.count > Self.textMax {
            fail(client, id, .invalid, "A message can be \(Self.textMax / 1024) KiB at most.")
            return chat.id.uuidString
        }
        let at = args.at.map { String($0.prefix(4096)) }
        // Into the other CLI: the whole conversation, carried as Import carries it.
        let across = args.provider.flatMap { $0 == chat.provider.id ? nil : $0 }
        if across != nil, at != nil {
            fail(client, id, .invalid, "A fork into another CLI carries the whole conversation: leave out at.")
            return chat.id.uuidString
        }
        let message = args.text.flatMap { $0.isEmpty ? nil : $0 }
        Task { @MainActor [weak self, weak client] in
            let start = across == nil ? await chat.arsenalForkStart(at: at) : nil
            // Its access, its reach and the limits again, after the wait for the CLI.
            guard let self, let client, AgentChannel.current === self, self.tier(client) >= .drive else { return }
            guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), chat === own || chat.noFreer(than: own),
                let window = AgentReads.workspace(of: chat)
            else {
                let own = client.chat.flatMap { AgentReads.chatsByID()[$0] }
                return self.fail(client, id, .notOwn, own.map { chat.freerLine(than: $0) } ?? Chat.freerLine(always: false))
            }
            guard self.roomForNew(client, id) else { return }
            let opened: Result<Chat, ArsenalRefusal>
            if let across {
                opened = await window.arsenalForkAcross(chat, to: across, model: args.model, under: own)
                guard AgentChannel.current === self, self.tier(client) >= .drive else { return }
            } else {
                switch start {
                case .failure(let refusal): opened = .failure(refusal)
                case .success(let (start, draft)):
                    opened = window.arsenalOpenFork(chat, start, draft: draft, model: args.model, message: message != nil)
                case nil: return
                }
            }
            switch opened {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let fork):
                self.spentNew(fork, client)
                var said = (across == nil ? "Forked it." : "Forked it into \(fork.provider.name).") + self.placed(fork, opened: true, args, client)
                if let message {
                    let sent = self.ruled(message, to: fork, client)
                    switch fork.arsenalSend(sent, from: self.callerName(client), sender: self.callerSender(client), reportTo: self.reportTo(args, client)) {
                    case .success: said += " Sent."
                    case .failure(let refusal): said += " " + refusal.message
                    }
                }
                let forkId = fork.id.uuidString
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: forkId, message: said, short: AgentReads.short(forkId))))
            }
        }
        return chat.id.uuidString
    }

    // MARK: Waiting

    /// Until the chat's turn ends or a card asks (or `timeout`, 300 s at most): its state and last
    /// answer. Held by the follow taps, so nothing polls; only the command counts toward the limit.
    private func wait(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        if let ask = args.ask { return waitAsk(ask, args, client, id) }
        guard let chat = resolve(args.chat, client, id) else { return nil }
        let chatId = chat.id.uuidString
        guard chatId != client.chat else {
            fail(client, id, .refused, "Not this chat: its turn is the one asking.")
            return chatId
        }
        guard AgentReads.state(chat) == "working" else {
            waited(client, id, chat, timedOut: false)
            return chatId
        }
        guard client.waits[chatId] == nil else {
            fail(client, id, .refused, "Already waiting on that chat.")
            return chatId
        }
        let wait = Client.Wait(id: id)
        client.waits[chatId] = wait
        followsChanged()
        let seconds = min(max(args.timeout ?? Self.waitMax, 1), Self.waitMax)
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self, weak client] in
            MainActor.assumeIsolated {
                guard let self, let client, client.waits[chatId]?.token == wait.token else { return }
                client.waits[chatId] = nil
                if let chat = AgentReads.chatsByID()[chatId] {
                    self.waited(client, id, chat, timedOut: true)
                } else {
                    self.fail(client, id, .noChat, "That chat closed.")
                }
                self.followsChanged()
            }
        }
        return chatId
    }

    private func waited(_ client: Client, _ id: String, _ chat: Chat, timedOut: Bool) {
        let answer = chat.transcript.entries.last { $0.kind == .answer }.flatMap { AgentReads.row($0, folder: chat.folder).text }
        send(client, AgentResult(id: id, ok: true, data: AgentWaited(
            chat: chat.id.uuidString, state: AgentReads.state(chat), answer: answer, cards: AgentReads.cards(chat).count, timedOut: timedOut)))
    }

    /// Waits on a chat no longer there, or no longer readable: answered so.
    private func endWaits(_ client: Client, keeping readable: Set<String>) {
        for (chatId, wait) in client.waits where !readable.contains(chatId) {
            fail(client, wait.id, .noChat, "That chat closed, or can't be read now.")
            client.waits[chatId] = nil
        }
    }

    private func done(_ outcome: Result<String, ArsenalRefusal>, _ chat: Chat, _ client: Client, _ id: String) {
        switch outcome {
        case .success(let message):
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chat.id.uuidString, message: message)))
        case .failure(let refusal):
            fail(client, id, .refused, refusal.message)
        }
    }

    private func fail(_ client: Client, _ id: String, _ code: AgentCode, _ message: String) {
        lastResult = code.rawValue
        send(client, AgentResult<AgentEmpty>(id: id, ok: false, code: code, message: message))
    }

    /// A chat's caller refused for having no grant: what the agent tells the user.
    static let offLine = AgentTools.offLine()

    static func message(_ code: AgentCode) -> String { ArsenalRules.message(code) }

    private func resolve(_ ref: String?, _ client: Client, _ id: String, in scope: Workspace? = nil) -> Chat? {
        guard let ref, !ref.isEmpty else {
            fail(client, id, .noChat, "Name a chat: its title, its short id, or . for this one.")
            return nil
        }
        let (found, chats) = lookup(ref, client, in: scope)
        switch found {
        case .chat(let found):
            if let chat = chats[found] { return chat }
            fail(client, id, .noChat, "That chat isn't open in Kore.")
        case .none:
            fail(client, id, .noChat, "No open chat matches \u{201C}\(ref)\u{201D}.")
        case .notInChat:
            fail(client, id, .noChat, "This caller isn't in a Kore chat, so . names none.")
        case .ambiguous(let ids):
            let names = ids.compactMap { chats[$0] }.map { "\(AgentReads.short($0.id.uuidString)) \($0.title)" }
            fail(client, id, .ambiguous, "Several chats match: " + names.joined(separator: ", "))
        }
        return nil
    }

    /// The open chats `ref` names for this caller, and those it looked among: only what it may read
    /// (the rest isn't there to it, not even by its id), and with `scope` only that window's.
    private func lookup(_ ref: String, _ client: Client, in scope: Workspace?) -> (found: AgentRefs.Found, chats: [String: Chat]) {
        let readable = AgentReads.readable(own: client.chat).filter { chat in scope.map { AgentReads.workspace(of: chat) === $0 } ?? true }
        let chats = Dictionary(readable.map { ($0.id.uuidString, $0) }, uniquingKeysWith: { a, _ in a })
        let titled = chats.values.map { (id: $0.id.uuidString, title: $0.title) }
        return (AgentRefs.resolve(ref, chats: titled, own: client.chat), chats)
    }

    /// The window a history read or an open is for: the caller's own chat's, or with Act unlimited
    /// that of any folder a Kore window has open (the owner, 2026-11-15). A caller outside Kore's
    /// chats has no folder of its own.
    private func window(_ args: AgentArgs, _ client: Client, _ id: String) -> Workspace? {
        guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), let workspace = AgentReads.workspace(of: own) else {
            fail(client, id, .noWindow, "Past chats can be read only from a chat in Kore, for its own folder.")
            return nil
        }
        guard let folder = args.folder else { return workspace }
        let named = Self.windows(named: folder, from: workspace)
        if named.contains(where: { $0 === workspace }) { return workspace }
        guard tier(client) >= .drive else {
            fail(client, id, .noWindow, "Past chats can be read only for this chat's own folder: other folders need Act unlimited.")
            return nil
        }
        guard let other = named.first else {
            fail(client, id, .noWindow, "No Kore window has that folder open.")
            return nil
        }
        return other
    }

    /// The open windows `folder` names, as a chat in `home` names one, the same on the Mac and on a
    /// box: a path on the chat's own device (under its folder when relative), `device:path`, or the
    /// folder as `kore_list_chats` shows it.
    static func windows(named folder: String, from home: Workspace) -> [Workspace] {
        let open = AgentReads.workspaces()
        let listed = open.filter { ($0.boxFolder ?? LinkSnapshot.homeRelative($0.folder.path)) == folder }
        guard case .success(let place) = ArsenalFetch.place(folder, base: home.arsenalPlace, names: Workspace.arsenalBoxNames()) else { return listed }
        return open.filter { $0.arsenalIsFolder(place) } + listed
    }

    /// A past chat opened as History opens it (`Workspace.arsenalOpen`), in its folder's window, in
    /// front: a new chat for the limits when it wasn't open already.
    private func openChat(_ args: AgentArgs, _ client: Client, _ id: String) -> String? {
        guard let session = args.session, !session.isEmpty, session.utf8.count <= 128 else {
            fail(client, id, .invalid, "Name the past chat: its session id, as kore history shows it.")
            return nil
        }
        guard let own = client.chat.flatMap({ AgentReads.chatsByID()[$0] }), let window = window(args, client, id) else { return nil }
        guard roomForNew(client, id) else { return nil }
        // A box window's opens over the link: answered when the box has it.
        Task { @MainActor [weak self, weak client] in
            let result = await window.arsenalOpen(session: session, under: own, quiet: args.silent == true)
            guard let self, let client, AgentChannel.current === self else { return }
            switch result {
            case .failure(let refusal):
                self.fail(client, id, .refused, refusal.message)
            case .success(let (chat, opened)):
                if opened { self.spentNew(chat, client) }
                let chatId = chat.id.uuidString
                let message = (opened ? "Opened “\(AgentReads.title(chat.title))”." : args.silent == true ? "It was open." : "It was open: in front.") + self.placed(chat, opened: opened, args, client)
                self.send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chatId, message: message, short: AgentReads.short(chatId))))
            }
        }
        // Its log line names no chat: the one it opens isn't known yet.
        return nil
    }

    // MARK: Following

    private func follow(_ chat: Chat, _ id: String, _ args: AgentArgs, _ client: Client) {
        let chatId = chat.id.uuidString
        let entries = chat.transcript.entries
        let count = min(max(args.last ?? AgentReads.page, 0), AgentReads.pageMax)
        var follow = Client.Follow(id: id, state: AgentReads.state(chat))
        for e in entries.suffix(AgentReads.followWindow) { follow.marks[e.id] = AgentReads.mark(e) }
        client.follows[chatId] = follow
        let rows = entries.suffix(count).map { AgentReads.row($0, folder: chat.folder) }
        send(client, AgentResult(id: id, ok: true, data: AgentRows(chat: chatId, rows: rows, more: entries.count > count)))
        followsChanged()
    }

    /// The taps are on exactly while some caller follows a chat.
    private func followsChanged() {
        let following = AgentChannel.current === self && clients.values.contains { !$0.follows.isEmpty || !$0.waits.isEmpty }
        AgentTaps.on = following
        AgentTaps.event = following ? { chat, _ in AgentChannel.current?.noted(chat) } : nil
        if !following { dirty = [] }
    }

    private func noted(_ chat: Chat) {
        let id = chat.id.uuidString
        guard clients.values.contains(where: { $0.follows[id] != nil || $0.waits[id] != nil }) else { return }
        dirty.insert(id)
        guard !flushDue else { return }
        flushDue = true
        // Events come in bursts while a turn streams: one look per tenth of a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                self?.flushDue = false
                self?.flush()
            }
        }
    }

    /// Each followed chat that changed: its new and changed rows, and its status if it moved.
    private func flush() {
        guard AgentChannel.current === self, !dirty.isEmpty else { return }
        let ids = dirty
        dirty = []
        // A wait ends when its chat's turn does, or a card asks.
        let open = AgentReads.chatsByID()
        for client in clients.values where !client.waits.isEmpty {
            for chatId in ids {
                guard let wait = client.waits[chatId], let chat = open[chatId], AgentReads.state(chat) != "working" else { continue }
                client.waits[chatId] = nil
                waited(client, wait.id, chat, timedOut: false)
            }
        }
        for client in clients.values where !client.follows.isEmpty {
            let readable = AgentReads.readable(own: client.chat)
            for chatId in ids {
                guard var follow = client.follows[chatId] else { continue }
                guard let chat = readable.first(where: { $0.id.uuidString == chatId }) else {
                    send(client, AgentEvent(id: follow.id, chat: chatId, event: "gone"))
                    client.follows[chatId] = nil
                    continue
                }
                let state = AgentReads.state(chat)
                // The marks are what this caller was sent: a row still growing keeps its old one.
                var marks: [UUID: Int] = [:]
                for e in chat.transcript.entries.suffix(AgentReads.followWindow) {
                    let mark = AgentReads.mark(e)
                    if follow.marks[e.id] != mark, AgentReads.settled(e) || state != "working" {
                        send(client, AgentEvent(id: follow.id, chat: chatId, event: "row", row: AgentReads.row(e, folder: chat.folder)))
                        marks[e.id] = mark
                    } else {
                        marks[e.id] = follow.marks[e.id]
                    }
                }
                follow.marks = marks
                if state != follow.state {
                    follow.state = state
                    send(client, AgentEvent(id: follow.id, chat: chatId, event: "state", state: state))
                }
                client.follows[chatId] = follow
            }
        }
        followsChanged()
    }

    // MARK: Lines

    /// Encoded and masked on the channel's queue: a page of long rows costs the main thread
    /// nothing. Every line a caller gets comes through `encode`.
    /// Every line to a caller. A result to a chat's agent carries the reports waiting for that
    /// chat (`Chat.arsenalTakeReports`): given once, then chips in its transcript.
    private func send(_ client: Client, _ value: some Encodable & Sendable) {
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

    /// One tool call from a box chat's agent (link 1.6, `AgentBoxCalls`): run as a caller in that
    /// chat would run it, against the chat's tier and its limits, and answered with the line its
    /// command's result (or refusal) would be. Its lines go nowhere else.
    func boxCall(chat: String, _ name: String, _ args: [String: Any]) async -> Data {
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
                done.resume(returning: line)
            }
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
