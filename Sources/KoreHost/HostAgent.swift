import AgentTools
import Foundation
import KoreCore
import KoreModel
import LinkProtocol
import src

struct HostToolCall {
    weak var client: LinkClient?
    let chatId: String
    let tool: String
    let given: AgentTools.Object
    let socket: HostSocket
    let timer: DispatchWorkItem
    var req = ""
    var tier = ""
    var spends: Spend?
    var merged = false

    enum Spend { case send, new }
}

extension HostDaemon {
    static let askersMax = 16

    func server(for chat: Chat) -> KoreReach.Server? {
        guard let hc = chats.first(where: { $0.chat === chat }) else { return nil }
        hc.serverGiven = true
        var server = KoreReach.Server(
            command: mcpCommand, arguments: ["mcp"], pathFolder: koreFolder(), instructions: HostServices.toolInstructions,
            variables: ["KORE_AGENT_SOCKET": paths.agentSocket.path, KoreReach.chatVariable: hc.id], approved: true)
        server.passInEnvironment = false
        return server
    }

    func koreFolder() -> String? {
        let folder = paths.runtime.appendingPathComponent("bin", isDirectory: true)
        let link = folder.appendingPathComponent("kore")
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: link.path)) == mcpCommand.path { return folder.path }
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if (try? fm.attributesOfItem(atPath: link.path)) != nil { try fm.removeItem(at: link) }
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: mcpCommand.path)
            return folder.path
        } catch {
            HostJournal.note("kore link failed", ["reason": "\(error)"])
            return nil
        }
    }

    @discardableResult
    func arsenalSaid(_ tier: String?, until: Int64? = nil, _ hc: HostChat) -> Bool {
        let next = tier.flatMap { BoxTools.tiers.contains($0) ? $0 : nil }
        let before = hc.arsenal
        let saved = hc.setArsenal(next, until: until, byBox: true)
        if hc.arsenal != before { hc.stamp() }
        return saved
    }

    func tierSaid(_ tier: String?, until: Int64?, rev: Int?, _ hc: HostChat) -> (line: String, code: ResultCode)? {
        let next = tier.flatMap { BoxTools.tiers.contains($0) ? $0 : nil }
        let held = hc.record.arsenal == "device" && !hc.arsenalEnded ? hc.record.arsenalUntil : nil
        let raises = HostChat.raises(from: (hc.arsenal, held), to: (next, next == "device" ? until : nil))
        if raises {
            if hc.lowerHeld != nil { return (HostChat.heldLine, .conflict) }
            let fresh = rev.map { $0 == (hc.record.arsenalRev ?? 0) } ?? (hc.record.arsenalByBox != true && hc.versioned != true)
            guard fresh else { return ("Its Arsenal tier changed on \(Self.boxName) since this was set: look again.", .conflict) }
            if !arsenalSwitch.on {
                guard rev != nil else { return ("Arsenal is off on \(Self.boxName).", .conflict) }
                guard setSwitch(true, by: hc.id, reason: "raise") else { return ("Kore couldn't save that on \(Self.boxName); it stays as it was.", .conflict) }
            }
        }
        let before = hc.arsenal
        let saved = hc.setArsenal(next, until: until, byBox: !raises, versioned: rev != nil)
        if hc.arsenal != before { hc.stamp() }
        guard saved else {
            return raises ? ("Kore couldn't save that tier on \(Self.boxName); it stays as it was.", .conflict) : (HostChat.heldLine, .busy)
        }
        return nil
    }

    func openAgentSocket() {
        do {
            agentListener = try HostListener(path: paths.agentSocket) { [weak self] socket in self?.asking(socket) }
        } catch {
            HostJournal.note("agent socket failed", ["reason": "\(error)"])
        }
    }

    private func asking(_ socket: HostSocket) {
        guard askers.count < Self.askersMax else { return socket.close() }
        let key = ObjectIdentifier(socket)
        askers[key] = (socket, false)
        socket.start(
            max: LinkFrame.inboundMax,
            frame: { [weak self] data in
                guard let self, let asker = self.askers[key], !asker.asked else { return }
                self.askers[key]?.asked = true
                self.ask(data, asker.socket)
            },
            ended: { [weak self, weak socket] in
                guard let self else { return }
                self.askers[key] = nil
                if let socket { self.serviceAskerGone(socket) }
                for (id, call) in self.toolCalls where ObjectIdentifier(call.socket) == key {
                    call.timer.cancel()
                    self.toolCalls[id] = nil
                    self.journalTool(call.chatId, call.tool, by: "mac", result: "caller_gone", req: call.req, tier: call.tier, device: call.client?.rowMark)
                }
            })
    }

    private func ask(_ data: Data, _ socket: HostSocket) {
        func reply(_ text: String) { socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, text: text))) }
        if let send = try? JSONDecoder().decode(BoxServiceSend.self, from: data), send.t == BoxServiceSend.type {
            _ = socket.send(BoxTools.encode(serviceSent(send, peer: socket.peerPid)))
            return
        }
        if let allow = try? JSONDecoder().decode(BoxServiceAllow.self, from: data), allow.t == BoxServiceAllow.type {
            return serviceAllow(allow, peer: socket.peerPid, socket: socket)
        }
        if let admin = try? JSONDecoder().decode(BoxAdminAsk.self, from: data), admin.t == BoxAdminAsk.type {
            let refused = adminRefusal(admin.what, peer: socket.peerPid)
            _ = socket.send(BoxTools.encode(BoxToolResult(id: "", ok: refused == nil, code: refused == nil ? nil : AgentCode.denied.rawValue, text: refused ?? "")))
            return
        }
        guard let ask = try? JSONDecoder().decode(BoxToolAsk.self, from: data), ask.t == BoxToolAsk.type else { return reply("Not a tool call.") }
        guard let hc = chat(ask.chatId), let live = hc.chat, callerChat(socket.peerPid, ask) == live.id.uuidString else {
            HostJournal.note("tool refused", ["reason": "caller", "pid": "\(socket.peerPid)"])
            return reply("This process isn't one of kore-host's chats.")
        }
        toolSerial += 1
        let req = "r\(toolSerial)"
        let tier = tier(hc).rawValue
        let held = (boxArsenal.inFlight[hc.id] ?? 0) + toolCalls.values.filter { $0.chatId == hc.id }.count
        guard held < AgentTools.callsAtOnce else {
            journalTool(hc.id, ask.tool, by: "box", result: AgentCode.rateLimited.rawValue, req: req, tier: tier)
            socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: AgentCode.rateLimited.rawValue, text: AgentTools.tooManyLine)))
            return
        }
        let given = (try? ask.args?.encoded()).flatMap { try? JSONSerialization.jsonObject(with: $0) } as? AgentTools.Object ?? [:]
        let route = toolRoute(hc)
        let client: LinkClient? = switch route {
        case .one(let mac): mac
        default: nil
        }
        let owns = owner(hc, ask.tool, given)
        if owns == .here || (owns == .both && client == nil) { return answerHere(hc, ask.tool, given, socket, req: req) }
        guard boxArsenal.commands[hc.id, default: RateLimiter(limit: ArsenalRules.perMinute, per: 60)].take() else {
            journalTool(hc.id, ask.tool, by: "box", result: AgentCode.rateLimited.rawValue, req: req, tier: tier)
            _ = socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: AgentCode.rateLimited.rawValue, text: ArsenalRules.message(.rateLimited))))
            return
        }
        let command = AgentTools.tool(ask.tool, box: true)?.command
        let spends: HostToolCall.Spend? =
            command == AgentCommand.send.name ? .send : [AgentCommand.new.name, AgentCommand.fork.name].contains(command) ? .new : nil
        if let refusal = budgetRefusal(hc, spends) {
            journalTool(hc.id, ask.tool, by: "box", result: AgentCode.limit.rawValue, req: req, tier: tier)
            _ = socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: AgentCode.limit.rawValue, text: refusal)))
            return
        }
        if case .several(let macs) = route {
            journalTool(hc.id, ask.tool, by: "none", result: "ambiguous", req: req, tier: tier)
            return reply(Self.severalMacsLine(macs.map(\.shownName)))
        }
        guard let client else {
            let refused = unlinked(hc, ask.tool, given)
            journalTool(hc.id, ask.tool, by: "none", result: refused.code ?? "not_connected", req: req, tier: tier)
            _ = socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: refused.code, text: refused.text)))
            return
        }
        toolSerial += 1
        let id = "a\(toolSerial)"
        let timer = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.answer(id, BoxToolResult(id: "", ok: false, text: AgentTools.noAnswerLine)) }
        }
        toolCalls[id] = HostToolCall(
            client: client, chatId: hc.id, tool: ask.tool, given: given, socket: socket, timer: timer, req: req, tier: tier, spends: spends, merged: owns == .both)
        client.sendRaw(BoxTools.encode(BoxToolCall(id: id, chatId: hc.id, tool: ask.tool, args: ask.args)))
        DispatchQueue.main.asyncAfter(deadline: .now() + HostToolServer.wait(ask.tool, ask.args), execute: timer)
    }

    func unlinked(_ hc: HostChat, _ tool: String, _ given: AgentTools.Object) -> (code: String?, text: String) {
        if tier(hc) == .off, let (code, text) = ArsenalRules.refusal(
            tool: tool, tier: .off, box: true, folder: given["folder"] != nil, own: ArsenalRules.namesOwn(given)) {
            return (code.rawValue, text)
        }
        if let window = given["window"] as? String, !window.isEmpty, !windowHere(window, of: hc) {
            return (AgentCode.noWindow.rawValue, "No window on \(Self.boxName) is called \(window.prefix(64)), and Kore on the Mac isn't connected to look there.")
        }
        if let ref = given["chat"] as? String, !ref.isEmpty, !resolvesHere(hc, ref) {
            return (AgentCode.noChat.rawValue, "No chat on \(Self.boxName) matches \u{201C}\(ref.prefix(80))\u{201D}, and Kore on the Mac isn't connected to look there.")
        }
        let command = AgentTools.tool(tool, box: true)?.command
        if [AgentCommand.remind.name, AgentCommand.reminders.name, AgentCommand.unremind.name].contains(command) { return (nil, Self.remindLine) }
        return (nil, Self.notConnected)
    }

    private func answerHere(_ hc: HostChat, _ tool: String, _ given: AgentTools.Object, _ socket: HostSocket, req: String) {
        boxArsenal.inFlight[hc.id, default: 0] += 1
        Task { [weak self] in
            guard let self else { return }
            let line = await self.arsenalCall(hc, tool, given, req: req)
            self.boxArsenal.inFlight[hc.id, default: 1] -= 1
            socket.send(BoxTools.encode(ArsenalRules.result(self.carryingReports(line, for: hc), id: "")))
        }
    }

    func carryingReports(_ line: Data, for hc: HostChat) -> Data {
        guard let chat = hc.chat, !chat.pendingReports.isEmpty,
            var object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
        else { return line }
        let taken = chat.arsenalTakeReports()
        guard !taken.isEmpty else { return line }
        object["reports"] = taken.map { report -> [String: Any] in
            var row: [String: Any] = ["name": report.name, "short": report.short, "outcome": report.outcome?.rawValue ?? "", "line": report.item ?? ""]
            if let last = report.last { row["last"] = last }
            return row
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])) ?? line
    }

    static let remindLine = "Reminders for a chat on this box are kept by Kore on your Mac for now, and it isn't connected: set it once it is."

    nonisolated static let adminInChatLine = "Devices are allowed and removed from your own shell on this box (SSH or its console), never from a Kore chat's."

    nonisolated static let adminUnknownLine = "kore-host couldn't tell this shell isn't a Kore chat's, so it changes no devices: use your own SSH or console shell."

    func adminRefusal(
        _ what: String, peer: Int32, process: (Int32) -> (parent: Int32, start: Double)? = GuardHere.process,
        cgroup: (Int32) -> String? = { ServiceCaller.here.cgroup($0) }
    ) -> String? {
        let lineage = GuardRoots.shared.lineage(under: peer, process: process)
        let line: String, why: String
        if case .chat(let id)? = lineage.owner {
            (line, why) = (Self.adminInChatLine, "chat " + id)
        } else if !lineage.known {
            (line, why) = (Self.adminUnknownLine, "untraced")
        } else if Self.inService(cgroup(peer), mine: cgroup(getpid())) {
            (line, why) = (Self.adminInChatLine, "service")
        } else {
            return nil
        }
        HostJournal.audit("device admin refused", ["what": String(what.prefix(32)), "why": why])
        return line
    }

    nonisolated static func inService(_ peer: String?, mine: String?) -> Bool {
        guard let mine, let peer, mine.hasSuffix(".service"), !mine.hasSuffix("/user@\(getuid()).service") else { return false }
        return peer == mine || peer.hasPrefix(mine + "/")
    }

    static let historyCommands: Set<String> = [AgentCommand.send.name, AgentCommand.archive.name, AgentCommand.unarchive.name, AgentCommand.open.name]

    static let noTabLine = "That chat isn't open in Kore on the Mac."

    enum MacRoute {
        case one(LinkClient)
        case none
        case several([LinkClient])

        var linked: Bool { if case .none = self { false } else { true } }
    }

    func toolRoute(_ hc: HostChat) -> MacRoute {
        let full = fullClients
        let following = full.filter { $0.streams(hc.id) }
        if following.count > 1, let shower = shower(of: Self.windowID(hc.record.folder)), following.contains(where: { $0 === shower }) { return .one(shower) }
        let candidates = following.isEmpty ? full : following
        switch candidates.count {
        case 0: return .none
        case 1: return .one(candidates[0])
        default: return .several(candidates)
        }
    }

    static func severalMacsLine(_ names: [String]) -> String {
        "\(names.count) Macs are linked (\(names.joined(separator: ", "))) and none of them shows this chat, so it wasn't sent to any. Open this chat on the Mac it's meant for, then try again."
    }

    func toolAnswered(_ data: Data, from client: LinkClient) {
        guard let result = try? JSONDecoder().decode(BoxToolResult.self, from: data), let call = toolCalls[result.id], call.client === client else { return }
        let fallsBack = result.code == AgentCode.noChat.rawValue
            && (result.text == Self.noTabLine || Self.historyCommands.contains(AgentTools.tool(call.tool, box: true)?.command ?? ""))
        if !result.ok, fallsBack, let hc = chat(call.chatId), AgentTools.tool(call.tool, box: true).map({ ArsenalOwnCommand(command: $0.command) != .showTab }) == true {
            toolCalls[result.id] = nil
            call.timer.cancel()
            HostJournal.note("tool route", ["req": call.req, "from": "mac", "to": "box", "why": result.text == Self.noTabLine ? "no_tab" : "no_chat"])
            return answerHere(hc, call.tool, call.given, call.socket, req: call.req)
        }
        let text = call.merged && result.ok ? chat(call.chatId).map { boxPart($0, call, added: result.text) } ?? result.text : result.text
        answer(result.id, BoxToolResult(id: "", ok: result.ok, code: result.code, text: text))
    }

    func boxPart(_ hc: HostChat, _ call: HostToolCall, added macText: String) -> String {
        guard let tool = AgentTools.tool(call.tool, box: true),
            case .answer(.ok(let data), _) = ArsenalCommands.run(self, hc, tool.command, decoded(AgentTools.arguments(tool, call.given))),
            let here = (try? JSONSerialization.jsonObject(with: ArsenalRules.encode(data))) as? AgentTools.Object
        else { return macText }
        return Self.merged(here, mac: macText)
    }

    static func merged(_ here: AgentTools.Object, mac macText: String) -> String {
        let mac = (try? JSONSerialization.jsonObject(with: Data(AgentTools.withoutReports(macText).utf8))) as? AgentTools.Object ?? [:]
        var merged = here
        for (key, identity) in [("chats", ["id"]), ("cards", ["chat", "id"]), ("windows", ["name", "folder"])] {
            func named(_ item: AgentTools.Object) -> String { identity.map { "\(item[$0] ?? "")" }.joined(separator: "|") }
            let mine = here[key] as? [AgentTools.Object] ?? []
            let seen = Set(mine.map(named))
            let theirs = (mac[key] as? [AgentTools.Object] ?? []).filter { !seen.contains(named($0)) }
            if !mine.isEmpty || !theirs.isEmpty { merged[key] = mine + theirs }
        }
        return AgentTools.withReports(AgentTools.text(merged), AgentTools.reportLines(inNote: macText))
    }

    func toolCallsEnded(_ client: LinkClient) {
        for (id, call) in toolCalls where call.client === client || call.client == nil {
            answer(id, BoxToolResult(id: "", ok: false, text: Self.notConnected))
        }
    }

    private func answer(_ id: String, _ result: BoxToolResult) {
        guard let call = toolCalls.removeValue(forKey: id) else { return }
        call.timer.cancel()
        if result.ok { spend(call.chatId, call.spends) }
        let ended = result.ok ? "ok" : result.code ?? (result.text == AgentTools.noAnswerLine ? "no_answer" : result.text == Self.notConnected ? "not_connected" : "refused")
        journalTool(call.chatId, call.tool, by: "mac", result: ended, req: call.req, tier: call.tier, device: call.client?.rowMark)
        guard let live = chat(call.chatId)?.chat, !live.pendingReports.isEmpty else {
            _ = call.socket.send(BoxTools.encode(result))
            return
        }
        let lines = live.arsenalTakeReports().compactMap(\.item).filter { !$0.isEmpty }
        call.socket.send(BoxTools.encode(BoxToolResult(id: result.id, ok: result.ok, code: result.code, text: AgentTools.withReports(result.text, lines))))
    }

    static func chatByAncestry(_ pid: Int32) -> String? {
        guard pid > 1, case .chat(let id)? = GuardRoots.shared.owner(under: pid, process: GuardHere.process) else { return nil }
        return id
    }

    static var notConnected: String { "Kore isn't connected to \(ProcessInfo.processInfo.hostName) right now." }

    package static func same(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count, !x.isEmpty else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

extension HostDaemon {
    func budgetRefusal(_ hc: HostChat, _ spends: HostToolCall.Spend?) -> String? {
        switch spends {
        case .send:
            guard let free = boxArsenal.sends[hc.id, default: RateLimiter(limit: ArsenalRules.sendsPerMinute, per: 60)].nextFree() else { return nil }
            return "\(ArsenalRules.sendsPerMinute) messages a minute at most: " + ArsenalRules.freesUp(free)
        case .new:
            guard let free = boxArsenal.news[hc.id, default: RateLimiter(limit: ArsenalRules.newPerHour, per: 3600)].nextFree() else { return nil }
            return "\(ArsenalRules.newPerHour) new chats an hour at most: " + ArsenalRules.freesUp(free)
        case nil:
            return nil
        }
    }

    func spend(_ chatId: String, _ spends: HostToolCall.Spend?) {
        switch spends {
        case .send: _ = boxArsenal.sends[chatId, default: RateLimiter(limit: ArsenalRules.sendsPerMinute, per: 60)].take()
        case .new: _ = boxArsenal.news[chatId, default: RateLimiter(limit: ArsenalRules.newPerHour, per: 3600)].take()
        case nil: break
        }
    }
}
