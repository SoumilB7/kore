import AgentTools
import Foundation
import KoreCore
import KoreModel
import LinkProtocol
import src

// Link 1.6, Arsenal on a box (`docs/link-1.4-box.md`): a box chat's agent uses Kore's `kore_app`
// tools. kore-host gives every chat's CLI its own MCP server, `kore-host mcp`; each call comes to
// the daemon on `agent.sock` with the chat's id and the secret its CLI was started with. A call
// about the box's own chats kore-host answers itself (`HostArsenal`), by the tier the Mac last said;
// the rest goes on to the Mac as `agent.call`, which decides and answers (`agent.result`). Idle,
// this is one more listening socket.

/// A call passed to the Mac, waiting for its answer.
struct HostToolCall {
    weak var client: LinkClient?
    let chatId: String
    /// The call, for the box to answer itself when the Mac has no tab of the chat.
    let tool: String
    let given: AgentTools.Object
    let socket: HostSocket
    let timer: DispatchWorkItem
    /// The request's id and the caller's tier as it was asked, for its one journal line.
    var req = ""
    var tier = ""
    /// The budget its command spends here once the Mac says it went (F39): `chat.send`'s or a new
    /// chat's.
    var spends: Spend?
    /// A read of every device's: the box's part goes with the Mac's answer (`boxPart`).
    var merged = false

    enum Spend { case send, new }
}

extension HostDaemon {
    /// Calls being asked at once (each one `kore-host mcp` connection).
    static let askersMax = 16

    /// The `kore_app` server, given to every chat's CLI as the Mac gives its own: each tool call
    /// goes to the Mac, which answers it under the chat's tier there (off: refused, saying how to
    /// turn it on). A tier that changes needs no new CLI, so a chat that's always working (a long
    /// turn, a background command) has its tools the moment Arsenal is turned on.
    func server(for chat: Chat) -> KoreReach.Server? {
        guard let hc = chats.first(where: { $0.chat === chat }) else { return nil }
        hc.serverGiven = true
        var server = KoreReach.Server(
            command: mcpCommand, arguments: ["mcp"], pathFolder: koreFolder(), instructions: HostServices.toolInstructions,
            variables: ["KORE_AGENT_SOCKET": paths.agentSocket.path, KoreReach.chatVariable: hc.id], approved: true)
        server.passInEnvironment = false
        return server
    }

    /// `kore` for a box chat's shell, as a Mac chat has it (`HostCommand`): a folder in the runtime
    /// one holding a link named `kore` to this binary, for the front of the CLI's PATH. Made again
    /// when the binary moved; nil when it can't be made.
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

    /// The chat's tier, set by the box itself (Stop all, an open's Arsenal off): kept in its
    /// record, for its meta, its notes and the calls the box answers itself. The box is the
    /// tier's one writer (S1): a client proposes (`tierSaid`); a message or a follow never sets it.
    /// Its CLI has the server whatever the tier (`server(for:)`), so nothing starts again.
    /// With Device, `until` is when it ends (`HostChat.arsenalEnded`).
    /// Whether it's saved (M3; a lower not saved is held and tried again).
    @discardableResult
    func arsenalSaid(_ tier: String?, until: Int64? = nil, _ hc: HostChat) -> Bool {
        let next = tier.flatMap { BoxTools.tiers.contains($0) ? $0 : nil }
        let before = hc.arsenal
        let saved = hc.setArsenal(next, until: until, byBox: true)
        if hc.arsenal != before { hc.stamp() }
        return saved
    }

    /// A client's tier for a chat (`chat.setArsenal`), the box its one writer (S1): a lower tier
    /// (or the same) always goes; a higher one, or Device for longer, only from a client that
    /// saw the tier as it is now (`rev`), or, from an older Kore that names no version, only when
    /// the box didn't set it or lower it since and no client has named a version for it (M2).
    /// None while a lower isn't saved (M3). A Mac's old memory of a tier never comes back over the
    /// box's (RV1-1). The refusal, or nil once it's kept; a lower kept here but not yet saved is
    /// `.busy`, so the client keeps owing it.
    func tierSaid(_ tier: String?, until: Int64?, rev: Int?, _ hc: HostChat) -> (line: String, code: ResultCode)? {
        let next = tier.flatMap { BoxTools.tiers.contains($0) ? $0 : nil }
        let held = hc.record.arsenal == "device" && !hc.arsenalEnded ? hc.record.arsenalUntil : nil
        let raises = HostChat.raises(from: (hc.arsenal, held), to: (next, next == "device" ? until : nil))
        if raises {
            if hc.lowerHeld != nil { return (HostChat.heldLine, .conflict) }
            let fresh = rev.map { $0 == (hc.record.arsenalRev ?? 0) } ?? (hc.record.arsenalByBox != true && hc.versioned != true)
            guard fresh else { return ("Its Arsenal tier changed on \(Self.boxName) since this was set: look again.", .conflict) }
            // The box's switch off (F9): an owner's raise on the version seen turns it on, as a
            // Mac's first raise turns its own on; a remembered one (no version) doesn't.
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

    // MARK: agent.sock

    func openAgentSocket() {
        do {
            agentListener = try HostListener(path: paths.agentSocket) { [weak self] socket in self?.asking(socket) }
        } catch {
            HostJournal.note("agent socket failed", ["reason": "\(error)"])
        }
    }

    /// Held until the asker closes it, which it does once it has its answer.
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

    /// One call: from a process under a chat's own CLI (`callerChat`), to a connected Mac; a
    /// service's message, answered here (`serviceSent`); or `kore-host allow --service`, answered
    /// once the owner has (`serviceAllow`).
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
        // One id per request, from here to its one journal line (CX2-9).
        toolSerial += 1
        let req = "r\(toolSerial)"
        let tier = tier(hc).rawValue
        // As many at once as a chat on the Mac holds (`AgentTools.callsAtOnce`), here and at the Mac.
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
        // The box's part of a read of every device's: here, with the Mac's added when one is linked.
        if owns == .here || (owns == .both && client == nil) { return answerHere(hc, ask.tool, given, socket, req: req) }
        // Every call the chat makes counts here, the box's (F39): those only a Mac answers too.
        guard boxArsenal.commands[hc.id, default: RateLimiter(limit: ArsenalRules.perMinute, per: 60)].take() else {
            journalTool(hc.id, ask.tool, by: "box", result: AgentCode.rateLimited.rawValue, req: req, tier: tier)
            _ = socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: AgentCode.rateLimited.rawValue, text: ArsenalRules.message(.rateLimited))))
            return
        }
        // A send or a new chat the Mac makes for it: within this chat's budget here, spent once
        // the Mac says it went.
        let command = AgentTools.tool(ask.tool, box: true)?.command
        let spends: HostToolCall.Spend? =
            command == AgentCommand.send.name ? .send : [AgentCommand.new.name, AgentCommand.fork.name].contains(command) ? .new : nil
        if let refusal = budgetRefusal(hc, spends) {
            journalTool(hc.id, ask.tool, by: "box", result: AgentCode.limit.rawValue, req: req, tier: tier)
            _ = socket.send(BoxTools.encode(BoxToolResult(id: "", ok: false, code: AgentCode.limit.rawValue, text: refusal)))
            return
        }
        if case .several(let macs) = route {
            // Never "the last Mac" (INV-5, L5): which of them is meant isn't known, so none is.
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

    /// A call that is the Mac's, with no Mac linked: refused with why.
    func unlinked(_ hc: HostChat, _ tool: String, _ given: AgentTools.Object) -> (code: String?, text: String) {
        // At Off, the box's own refusal, as before a Mac could say otherwise.
        if tier(hc) == .off, let (code, text) = ArsenalRules.refusal(
            tool: tool, tier: .off, box: true, folder: given["folder"] != nil, own: ArsenalRules.namesOwn(given)) {
            return (code.rawValue, text)
        }
        // A window no box window is: none here, and the Mac wasn't there to look.
        if let window = given["window"] as? String, !window.isEmpty, !windowHere(window, of: hc) {
            return (AgentCode.noWindow.rawValue, "No window on \(Self.boxName) is called \(window.prefix(64)), and Kore on the Mac isn't connected to look there.")
        }
        // A chat it names that no box chat is: no such chat here, and the Mac wasn't there to look (T17).
        if let ref = given["chat"] as? String, !ref.isEmpty, !resolvesHere(hc, ref) {
            return (AgentCode.noChat.rawValue, "No chat on \(Self.boxName) matches \u{201C}\(ref.prefix(80))\u{201D}, and Kore on the Mac isn't connected to look there.")
        }
        // A reminder is kept by Kore on the Mac until the box keeps them (T6): said plainly.
        let command = AgentTools.tool(tool, box: true)?.command
        if [AgentCommand.remind.name, AgentCommand.reminders.name, AgentCommand.unremind.name].contains(command) { return (nil, Self.remindLine) }
        return (nil, Self.notConnected)
    }

    /// One call the box answers itself (`HostArsenal`), on the asker's socket.
    private func answerHere(_ hc: HostChat, _ tool: String, _ given: AgentTools.Object, _ socket: HostSocket, req: String) {
        boxArsenal.inFlight[hc.id, default: 0] += 1
        Task { [weak self] in
            guard let self else { return }
            let line = await self.arsenalCall(hc, tool, given, req: req)
            self.boxArsenal.inFlight[hc.id, default: 1] -= 1
            socket.send(BoxTools.encode(ArsenalRules.result(self.carryingReports(line, for: hc), id: "")))
        }
    }

    /// A result to a box chat's agent carries the reports waiting for that chat
    /// (`Chat.arsenalTakeReports`): given once, then chips in its transcript (F6).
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

    /// A box chat's reminders while no Mac is linked.
    static let remindLine = "Reminders for a chat on this box are kept by Kore on your Mac for now, and it isn't connected: set it once it is."

    /// Why a chat's shell can't change this box's devices.
    nonisolated static let adminInChatLine = "Devices are allowed and removed from your own shell on this box (SSH or its console), never from a Kore chat's."

    /// Why a shell kore-host can't place is refused device changes (FC3-1: closed, not open).
    nonisolated static let adminUnknownLine = "kore-host couldn't tell this shell isn't a Kore chat's, so it changes no devices: use your own SSH or console shell."

    /// A device change asked by the process `peer` (`kore-host devices …`): never from under a
    /// Kore chat's CLI (T5, F28), nor from a process kore-host can't trace, nor from one still in
    /// kore-host's own service (a chat's command detached from it, FC3-1); journaled. The
    /// refusal's words, or nil. What it can't see: a process the chat moved out of the service
    /// (`systemd-run`, `ssh localhost`), or the book's files edited directly.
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

    /// Whether a process's cgroup is in this kore-host's own systemd service (where every chat's
    /// command runs, detached or not); never when kore-host runs outside one (a shell, a Mac).
    nonisolated static func inService(_ peer: String?, mine: String?) -> Bool {
        guard let mine, let peer, mine.hasSuffix(".service"), !mine.hasSuffix("/user@\(getuid()).service") else { return false }
        return peer == mine || peer.hasPrefix(mine + "/")
    }

    /// Commands whose chat may be in the box's History, looked for there once the Mac has none by
    /// that name.
    static let historyCommands: Set<String> = [AgentCommand.send.name, AgentCommand.archive.name, AgentCommand.unarchive.name, AgentCommand.open.name]

    /// The Mac's refusal when it has no tab of the chat (its window there is closed): a call the
    /// box can answer is answered here instead.
    static let noTabLine = "That chat isn't open in Kore on the Mac."

    /// Where a call only a Mac answers goes (INV-5): the Mac showing the chat, else the one Mac
    /// following it, else the one Mac linked. Several and none of them the chat's: `several`,
    /// refused with their names, never sent to whichever linked last.
    enum MacRoute {
        case one(LinkClient)
        case none
        case several([LinkClient])

        var linked: Bool { if case .none = self { false } else { true } }
    }

    func toolRoute(_ hc: HostChat) -> MacRoute {
        let full = fullClients
        let following = full.filter { $0.streams(hc.id) }
        // D1: of the Macs following it, the one its window is shown on.
        if following.count > 1, let shower = shower(of: Self.windowID(hc.record.folder)), following.contains(where: { $0 === shower }) { return .one(shower) }
        let candidates = following.isEmpty ? full : following
        switch candidates.count {
        case 0: return .none
        case 1: return .one(candidates[0])
        default: return .several(candidates)
        }
    }

    /// Why a call that needs a Mac went to none of several (L5).
    static func severalMacsLine(_ names: [String]) -> String {
        "\(names.count) Macs are linked (\(names.joined(separator: ", "))) and none of them shows this chat, so it wasn't sent to any. Open this chat on the Mac it's meant for, then try again."
    }

    /// The Mac's answer: only from the connection the call went to.
    func toolAnswered(_ data: Data, from client: LinkClient) {
        guard let result = try? JSONDecoder().decode(BoxToolResult.self, from: data), let call = toolCalls[result.id], call.client === client else { return }
        // The Mac has no tab of the chat, or no chat by that name: one the box can answer is
        // answered here, from the box's own (its History too), so a name is looked for on both
        // before it's refused (CX2-7). One routing line, then the request's one outcome.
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

    /// A read of every device's chats: the box's own rows first, then the Mac's it hasn't (the
    /// Mac shows the box's chats too). The box's part alone when the Mac's can't be read.
    func boxPart(_ hc: HostChat, _ call: HostToolCall, added macText: String) -> String {
        guard let tool = AgentTools.tool(call.tool, box: true),
            case .answer(.ok(let data), _) = ArsenalCommands.run(self, hc, tool.command, decoded(AgentTools.arguments(tool, call.given))),
            let here = (try? JSONSerialization.jsonObject(with: ArsenalRules.encode(data))) as? AgentTools.Object
        else { return macText }
        return Self.merged(here, mac: macText)
    }

    /// The box's rows, then the Mac's the box hasn't (by chat, card or window), the Mac's reports kept.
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

    /// A Mac's connection ended: its calls are answered so.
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
        // Reports for the box chat go with the Mac's answer too.
        guard let live = chat(call.chatId)?.chat, !live.pendingReports.isEmpty else {
            _ = call.socket.send(BoxTools.encode(result))
            return
        }
        let lines = live.arsenalTakeReports().compactMap(\.item).filter { !$0.isEmpty }
        call.socket.send(BoxTools.encode(BoxToolResult(id: result.id, ok: result.ok, code: result.code, text: AgentTools.withReports(result.text, lines))))
    }

    /// The chat whose CLI `pid` runs under, by its ancestry (`GuardRoots`).
    static func chatByAncestry(_ pid: Int32) -> String? {
        guard pid > 1, case .chat(let id)? = GuardRoots.shared.owner(under: pid, process: GuardHere.process) else { return nil }
        return id
    }

    static var notConnected: String { "Kore isn't connected to \(ProcessInfo.processInfo.hostName) right now." }

    /// Compared in constant time.
    package static func same(_ a: String, _ b: String) -> Bool {
        let (x, y) = (Array(a.utf8), Array(b.utf8))
        guard x.count == y.count, !x.isEmpty else { return false }
        return zip(x, y).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}

extension HostDaemon {
    /// Why a send or a new chat a box chat asks the Mac for is past its budget here (F39), or nil.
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

    /// What the Mac did for a box chat, spent from its budget here.
    func spend(_ chatId: String, _ spends: HostToolCall.Spend?) {
        switch spends {
        case .send: _ = boxArsenal.sends[chatId, default: RateLimiter(limit: ArsenalRules.sendsPerMinute, per: 60)].take()
        case .new: _ = boxArsenal.news[chatId, default: RateLimiter(limit: ArsenalRules.newPerHour, per: 3600)].take()
        case nil: break
        }
    }
}
