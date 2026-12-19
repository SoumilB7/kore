import AgentTools
import AppKit
import Darwin
import Foundation
import HostClient
import KoreCore
import KoreUI
import KoreModel
import LinkProtocol
import src
import Tailnet

@MainActor
package final class AgentChannel {
    package private(set) static var current: AgentChannel?

    package static var directory: URL = KoreReach.defaultDirectory {
        didSet { KoreReach.socket = directory.appendingPathComponent(socketName).path }
    }
    package static let socketName = "kore.sock"

    static let perMinute = ArsenalRules.perMinute
    static let strikes = ArsenalRules.strikes
    static let logLinesPerMinute = 120
    static var commands = AgentCommand.all

    package let socketPath: String
    private let queue = DispatchQueue(label: "dev.kore.agent")
    private let listener: AgentListener
    private let slots = AgentSlots()
    var clients: [UUID: Client] = [:]
    var limits: [String: RateLimiter] = [:]
    private var strikesLeft: [String: RateLimiter] = [:]
    private var logBudgets: [String: RateLimiter] = [:]
    private var throttleLogged: [String: Date] = [:]
    static let sendsPerMinute = ArsenalRules.sendsPerMinute
    static let newPerHour = ArsenalRules.newPerHour
    static let madeOpen = ArsenalRules.madeOpen
    static let waitMax = ArsenalRules.waitMax
    var sendBudgets: [String: RateLimiter] = [:]
    var newBudgets: [String: RateLimiter] = [:]
    var made: [String: NSHashTable<Chat>] = [:]
    var dirty = Set<String>()
    var flushDue = false
    private var quitObserver: NSObjectProtocol?

    var waking: [WakeKey: [(Result<(chat: Chat, opened: Bool), ArsenalRefusal>) -> Void]] = [:]

    var wakeLookups: [ObjectIdentifier: (token: UUID, task: Task<Void, Never>)] = [:]

    final class Client {
        let token: UUID
        let connection: AgentConnection?
        let peer: AgentCaller.Peer?
        let answer: ((Data) -> Void)?
        var named = false
        var askingOwner = false
        var chat: String?
        var service: String?
        var servicePass = ""
        var follows: [String: Follow] = [:]
        var waits: [String: Wait] = [:]

        struct Wait {
            let id: String
            let token = UUID()
        }

        struct Follow {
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

        init(token: UUID, chat: String, answer: @escaping (Data) -> Void) {
            self.token = token
            connection = nil
            peer = nil
            self.answer = answer
            self.chat = chat
            named = true
        }

        func send(_ line: @escaping @Sendable () -> Data) {
            if let connection { connection.send(line) } else { answer?(line()) }
        }

        func finish(after last: Data) {
            if let connection { connection.finish(after: last) } else { answer?(last) }
        }

        var uncounted = false

        var key: String {
            if uncounted { return "box-call:" + token.uuidString }
            return service.map { "service:" + $0 } ?? chat.map { "chat:" + $0 } ?? "external"
        }
        var callerClass: String { service != nil ? "service" : chat == nil ? "external" : "chat" }
    }

    package static func sync() {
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
        Chat.arsenalChat = { key in AgentReads.chatsByID().values.first { ArsenalKeys.same($0.arsenalSenderKey, key) } }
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
        AgentTaps.closed = { _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { AgentChannel.current?.chatsClosed() } }
        }
        quitObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AgentChannel.current?.close(.stopped) }
        }
        UILog.event("agent-open")
    }

    private nonisolated static let tooMany = encode(AgentBye(code: .rateLimited, message: AgentTools.tooManyLine)) + Data([0x0A])
    private nonisolated static let unknownProcess = encode(AgentBye(code: .mismatch, message: "Kore couldn't tell which process this is.")) + Data([0x0A])
    private nonisolated static let switchedOff = encode(AgentBye(code: .stopped, message: "Agent control is off in Kore.")) + Data([0x0A])

    private nonisolated static func turnAway(_ fd: Int32, _ line: Data) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        _ = line.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        Darwin.close(fd)
    }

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

    private func accepted(_ fd: Int32, _ peer: AgentCaller.Peer) {
        let slots = self.slots
        let queue = self.queue
        func turnAway() {
            Darwin.close(fd)
            queue.async { slots.release(peer.pid) }
        }
        guard AgentChannel.current === self else { return turnAway() }
        AgentGrants.prune(open: Set(AgentReads.chatsByID().keys))
        guard AgentGrants.wanted else {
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
        Self.afterHello(AgentProto.helloWithin) { [weak self] in
            guard let self, let client = self.clients[token], !client.named, !client.askingOwner else { return }
            self.refuse(client, .invalid, "No hello.")
        }
    }

    static var afterHello: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, run in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(run) }
    }

    private final class ConnectionHolder: @unchecked Sendable {
        weak var connection: AgentConnection?
    }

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
                if client.askingOwner { continue }
                guard let message = try? JSONDecoder().decode(AgentIn.self, from: line) else {
                    return refuse(client, .invalid, "Not a JSON object.")
                }
                hello(message, client)
                continue
            }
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

    private func hello(_ message: AgentIn, _ client: Client) {
        guard message.type == "hello" else { return refuse(client, .invalid, "Say hello first.") }
        guard message.proto == AgentProto.version else { return refuse(client, .version, "Kore speaks agent protocol \(AgentProto.version).") }
        let verdict = AgentCaller.verdict(ancestors: client.peer?.ancestors ?? [], pass: message.pass, clis: AgentPasses.shared.pids())
        if message.service != nil || message.allow != nil {
            let outside = AgentCaller.verdict(ancestors: client.peer?.ancestors ?? [], pass: nil, clis: AgentPasses.shared.pids())
            if let allow = message.allow { return serviceAllowHello(allow, verdict: outside, client) }
            return serviceHello(message.service ?? "", pass: message.pass, verdict: outside, client)
        }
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

    func callerInfo(_ client: Client) -> AgentCallerInfo {
        let chat = client.chat.flatMap { AgentReads.chatsByID()[$0] }
        return AgentCallerInfo(
            class: client.callerClass, chat: client.chat, short: client.chat.map(AgentReads.short), title: chat.map { AgentReads.title($0.title) },
            device: chat.flatMap { AgentReads.deviceId($0.device) })
    }

    private func command(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) {
        lastResult = "ok"
        if client.service != nil { return serviceCommand(id, name, args, client) }
        var target: String?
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
            if lastResult == "ok", let kind = Self.deeds[name], let caller = callerChat(client) { caller.arsenalDid(kind) }
        }
        let known = Self.commands.contains { $0.name == name } ? name : "unknown"
        log("agent-cmd", client, ["caller": client.callerClass, "chat": client.chat, "cmd": known, "target": target, "result": lastResult])
        if code == .stopped { atOff ? refuse(client, .denied, Self.offLine) : refuse(client, .stopped, Self.message(.stopped)) }
    }

    static func allowed(_ tier: AgentTier) -> [AgentCommand] { tier == .off ? AgentCommand.atOff : AgentCommand.allowed(tier) }

    private func ownAtOff(_ name: String, _ args: AgentArgs, _ client: Client) -> Bool {
        guard name != AgentCommand.reminders.name, let ref = args.chat?.trimmingCharacters(in: .whitespaces), !ref.isEmpty, ref != "." else { return true }
        guard case .chat(let found) = lookup(ref, client, in: nil).found else { return false }
        return found == client.chat
    }

    var lastResult = "ok"

    lazy var arsenal = MacArsenal(self)

    private static let deeds: [String: ArsenalDeed.Kind] = [
        AgentCommand.close.name: .close, AgentCommand.closeWindow.name: .close, AgentCommand.rename.name: .rename, AgentCommand.model.name: .model,
        AgentCommand.mode.name: .mode, AgentCommand.remind.name: .remind,
    ]

    private func run(_ id: String, _ name: String, _ args: AgentArgs, _ client: Client) -> String? {
        switch ArsenalCommands.run(arsenal, client, name, args) {
        case .answer(let answer, let target):
            reply(client, id, answer)
            return target
        case .own(let own):
            return runOwn(own, id, name, args, client)
        }
    }

    func reply(_ client: Client, _ id: String, _ answer: ArsenalAnswer) {
        switch answer {
        case .ok(let value): send(client, AgentResult(id: id, ok: true, data: value))
        case .failed(let code, let message): fail(client, id, code, message)
        }
    }

    private func runOwn(_ own: ArsenalOwnCommand, _ id: String, _ name: String, _ args: AgentArgs, _ client: Client) -> String? {
        switch own {
        case .follow:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            follow(chat, id, args, client)
            readFromAfar(chat, client)
            return chat.id.uuidString
        case .unfollow:
            guard let chat = resolve(args.chat, client, id) else { return nil }
            client.follows[chat.id.uuidString] = nil
            followsChanged()
            send(client, AgentResult<AgentEmpty>(id: id, ok: true))
            return chat.id.uuidString
        case .open:
            return openChat(args, client, id)
        case .history:
            guard let workspace = window(args, client, id) else { return nil }
            let data = AgentReads.history(workspace, query: args.query, archived: args.archived ?? false, offset: args.offset ?? 0)
            send(client, AgentResult(id: id, ok: true, data: data))
            return nil
        case .remind:
            guard let chat = remindable(args, client, id) else { return nil }
            if [args.after, args.at, args.note].contains(where: { ($0?.utf8.count ?? 0) > 1024 }) {
                fail(client, id, .invalid, "Too long: say when, and a note of \(Chat.remindNoteMax) characters at most.")
                return chat.id.uuidString
            }
            let by = callerChat(client).map { AgentReads.title($0.title) } ?? "an agent"
            done(chat.arsenalRemind(after: args.after, at: args.at, note: args.note, by: by, mine: chat.id.uuidString == client.chat), chat, client, id)
            return chat.id.uuidString
        case .unremind:
            guard let chat = remindable(args, client, id) else { return nil }
            done(chat.arsenalUnremind(mine: chat.id.uuidString == client.chat), chat, client, id)
            return chat.id.uuidString
        case .reminders:
            let chats = tier(client) == .off ? callerChat(client).map { [$0] } ?? [] : AgentReads.readable(own: client.chat)
            send(client, AgentResult(id: id, ok: true, data: AgentReminders(reminders: chats.compactMap(AgentReads.reminder))))
            return nil
        case .new: return newChat(args, client, id)
        case .fork: return forkChat(args, client, id)
        case .wait: return wait(args, client, id)
        case .send: return sendChat(args, client, id)
        case .close: return closeChat(args, client, id)
        case .archive: return archiveChat(args, client, id, on: true)
        case .closeWindow: return closeWindow(args, client, id)
        case .unarchive: return archiveChat(args, client, id, on: false)
        case .ask: return askChat(args, client, id)
        case .reply: return replyAsk(args, client, id)
        case .fetch: return fetchFile(args, client, id)
        case .arrange: return arrangeTabs(args, client, id)
        case .showTab:
            guard let chat = changeable(args, client, id) else { return nil }
            guard let workspace = AgentReads.workspace(of: chat), workspace.arsenalShow(chat) else {
                fail(client, id, .noChat, "That chat has no tab of its own (it's on a board).")
                return chat.id.uuidString
            }
            send(client, AgentResult(id: id, ok: true, data: AgentDone(chat: chat.id.uuidString, message: "In front.")))
            return chat.id.uuidString
        }
    }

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

    static func reportObject(_ report: MessageSender) -> [String: Any] {
        var object: [String: Any] = ["name": report.name, "short": report.short, "outcome": report.outcome?.rawValue ?? "", "line": report.item ?? ""]
        if let last = report.last { object["last"] = last }
        return object
    }

    static func carrying(_ line: Data, reports: () -> [MessageSender]) -> Data? {
        guard var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], object["type"] as? String == "result" else { return nil }
        let taken = reports()
        guard !taken.isEmpty else { return nil }
        object["reports"] = taken.map(Self.reportObject)
        return try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
    }

    nonisolated static func encode(_ value: some Encodable) -> Data { ArsenalRules.encode(value) }

    func forgetBudgets(_ key: String) {
        limits[key] = nil
        strikesLeft[key] = nil
        sendBudgets[key] = nil
        newBudgets[key] = nil
    }

    func boxCall(chat: String, _ name: String, _ args: [String: Any], counted: Bool = true) async -> Data {
        await withCheckedContinuation { (done: CheckedContinuation<Data, Never>) in
            guard clients.values.filter({ $0.connection == nil && $0.chat == chat }).count < AgentSlots.perProcess else {
                return done.resume(returning: Self.encode(AgentBye(code: .rateLimited, message: AgentTools.tooManyLine)))
            }
            let token = UUID()
            var answered = false
            let client = Client(token: token, chat: chat) { [weak self] line in
                guard !answered else { return }
                answered = true
                self?.clients[token] = nil
                if !counted { self?.forgetBudgets("box-call:" + token.uuidString) }
                done.resume(returning: line)
            }
            client.uncounted = !counted
            clients[token] = client
            guard tier(client) != .off || AgentCommand.atOff.contains(where: { $0.name == name }) else { return refuse(client, .denied, Self.offLine) }
            let line = (try? JSONSerialization.data(withJSONObject: ["type": "cmd", "id": Self.boxCallID, "cmd": name, "args": args])) ?? Data()
            received([line], token)
            if !answered, clients[token] == nil { client.finish(after: Self.encode(AgentBye(code: .stopped, message: Self.message(.stopped)))) }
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

    package var connections: Int { clients.count }
    weak var newestConnection: AgentConnection?
    package var callers: [String] { clients.values.filter(\.named).map(\.key).sorted() }
}
